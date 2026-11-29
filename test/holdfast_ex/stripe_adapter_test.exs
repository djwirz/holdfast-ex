defmodule HoldfastEx.Payments.StripeTest do
  @moduledoc """
  The Stripe adapter against stubbed Stripe responses (spec §10), including the
  two the shared fake can't give: a `409` and a replayed `500`.
  """

  use ExUnit.Case, async: false

  alias HoldfastEx.Payments.Stripe

  @card %{customer_id: "cus_1", payment_method_id: "pm_1"}

  setup do
    Application.put_env(:holdfast_ex, :stripe_req_options, plug: {Req.Test, __MODULE__})
    Application.put_env(:holdfast_ex, :stripe_card_for, fn _user -> @card end)

    on_exit(fn ->
      Application.delete_env(:holdfast_ex, :stripe_req_options)
      Application.delete_env(:holdfast_ex, :stripe_card_for)
    end)
  end

  defp request(overrides \\ %{}) do
    Map.merge(
      %{
        auction_id: "a-1",
        bid_id: "b-1",
        user_id: "u-1",
        amount: 1_500,
        placed_at: DateTime.utc_now()
      },
      overrides
    )
  end

  # Answers in turn, each `{method, path, fun}`, and records what was asked.
  defp stub(answers) do
    test = self()
    queue = start_supervised!({Agent, fn -> answers end})

    Req.Test.stub(__MODULE__, fn conn ->
      {method, path, answer} = Agent.get_and_update(queue, fn [next | rest] -> {next, rest} end)
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      conn = Plug.Conn.fetch_query_params(conn)
      send(test, {:asked, conn.method, conn.request_path, URI.decode_query(body), conn})
      assert {conn.method, conn.request_path} == {method, path}
      answer.(conn)
    end)
  end

  defp reply(status, body, headers \\ []) do
    fn conn ->
      headers
      |> Enum.reduce(conn, fn {name, value}, c -> Plug.Conn.put_resp_header(c, name, value) end)
      |> Plug.Conn.put_status(status)
      |> Req.Test.json(body)
    end
  end

  defp intent(status, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "pi_1",
        "status" => status,
        "amount_capturable" => if(status == "requires_capture", do: 1_500, else: 0),
        "metadata" => %{"holdfast_ex_bid_id" => "b-1", "holdfast_ex_auction_id" => "a-1"}
      },
      extra
    )
  end

  defp page(intents, more? \\ false), do: reply(200, %{"data" => intents, "has_more" => more?})

  defp error(status, fields, headers \\ []),
    do: reply(status, %{"error" => fields}, headers)

  @create {"POST", "/v1/payment_intents"}
  @list {"GET", "/v1/payment_intents"}

  defp on({method, path}, answer), do: {method, path, answer}

  test "a hold is a confirmed, off-session, manual-capture intent keyed by the bid" do
    stub([on(@create, reply(200, intent("requires_capture")))])

    assert Stripe.authorize(request()) == {:ok, "pi_1", 1_500}

    assert_received {:asked, "POST", _, form, conn}

    assert %{
             "amount" => "1500",
             "currency" => "usd",
             "customer" => "cus_1",
             "payment_method" => "pm_1",
             "allowed_payment_method_types[]" => "card",
             "capture_method" => "manual",
             "confirm" => "true",
             "off_session" => "true",
             "metadata[holdfast_ex_bid_id]" => "b-1",
             "metadata[holdfast_ex_auction_id]" => "a-1"
           } = form

    # Refused by Stripe at the pinned version; the real suite found it.
    refute Map.has_key?(form, "payment_method_types[]")
    assert Plug.Conn.get_req_header(conn, "idempotency-key") == ["b-1"]
    assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer sk_test_stubbed"]
    assert [_version] = Plug.Conn.get_req_header(conn, "stripe-version")
  end

  test "a 409, a key still in flight, is asked again later" do
    stub([on(@create, error(409, %{"code" => "idempotency_key_in_use"}))])
    assert Stripe.authorize(request()) == {:transient, :key_in_flight}
  end

  test "a 429 and a 503 are asked again later, and a lost connection too" do
    stub([
      on(@create, error(429, %{"code" => "rate_limit"})),
      on(@create, error(503, %{})),
      on(@create, &Req.Test.transport_error(&1, :closed))
    ])

    assert Stripe.authorize(request()) == {:transient, :rate_limited}
    assert Stripe.authorize(request()) == {:transient, {:status, 503}}
    assert Stripe.authorize(request()) == {:transient, :connection}
  end

  describe "a replayed 500" do
    @replayed {500, %{"type" => "api_error"}, [{"idempotent-replayed", "true"}]}

    defp replayed do
      {status, fields, headers} = @replayed
      error(status, fields, headers)
    end

    test "finds the hold by the bid id in its metadata, page by page" do
      other = intent("requires_capture", %{"id" => "pi_0", "metadata" => %{}})

      stub([
        on(@create, replayed()),
        on(@list, page([other], true)),
        on(@list, page([intent("requires_capture")]))
      ])

      assert Stripe.authorize(request()) == {:ok, "pi_1", 1_500}

      assert_received {:asked, "GET", _, _, first}
      assert first.query_params["customer"] == "cus_1"
      assert_received {:asked, "GET", _, _, second}
      assert second.query_params["starting_after"] == "pi_0"
    end

    test "with no hold to find, the bid is refused as a processing error" do
      stub([on(@create, replayed()), on(@list, page([intent("canceled")]))])
      assert Stripe.authorize(request()) == {:error, :processing_error}
    end

    test "if the lookup fails too, nothing is decided" do
      stub([on(@create, replayed()), on(@list, error(503, %{}))])
      assert Stripe.authorize(request()) == {:transient, "status_503"}
    end

    test "a first 500 that Stripe says to retry is retried, to get the saved answer" do
      stub([on(@create, error(500, %{}, [{"stripe-should-retry", "true"}]))])
      assert Stripe.authorize(request()) == {:transient, :server_error}
    end
  end

  test "declines carry Stripe's code, and authentication is its own reason" do
    stub([
      on(
        @create,
        error(402, %{"type" => "card_error", "code" => "card_declined", "decline_code" => "lost"})
      ),
      on(@create, error(402, %{"type" => "card_error", "code" => "authentication_required"})),
      on(@create, error(400, %{"code" => "amount_too_small"}))
    ])

    assert Stripe.authorize(request()) == {:error, "lost"}
    assert Stripe.authorize(request()) == {:error, :authentication_required}
    assert Stripe.authorize(request()) == {:error, "amount_too_small"}
  end

  test "an intent left needing action is cancelled and the bid refused" do
    stub([
      on(@create, reply(200, intent("requires_action"))),
      on({"POST", "/v1/payment_intents/pi_1/cancel"}, reply(200, intent("canceled")))
    ])

    assert Stripe.authorize(request()) == {:error, :authentication_required}
  end

  test "a bid older than Stripe keeps a key is looked up, never created again" do
    old = DateTime.add(DateTime.utc_now(), -24 * 60 * 60, :second)
    stub([on(@list, page([intent("requires_capture")]))])

    assert Stripe.authorize(request(%{placed_at: old})) == {:ok, "pi_1", 1_500}
  end

  test "without a saved card nobody is called" do
    Application.put_env(:holdfast_ex, :stripe_card_for, fn _user -> nil end)
    stub([])
    assert Stripe.authorize(request()) == {:error, "no_payment_method"}
  end

  test "a bug raises, and doesn't repeat Stripe's message" do
    stub([on(@create, error(401, %{"type" => "invalid_request_error", "message" => "sk_oops"}))])

    error = assert_raise RuntimeError, fn -> Stripe.authorize(request()) end
    refute error.message =~ "sk_oops"
  end

  describe "cancel and capture" do
    @cancel {"POST", "/v1/payment_intents/pi_1/cancel"}
    @capture {"POST", "/v1/payment_intents/pi_1/capture"}
    @one {"GET", "/v1/payment_intents/pi_1"}

    test "each attempt has its own key, and capture names the amount" do
      stub([
        on(@cancel, reply(200, intent("canceled"))),
        on(@cancel, reply(200, intent("canceled"))),
        on(@capture, reply(200, intent("succeeded")))
      ])

      assert Stripe.cancel("pi_1") == :ok
      assert Stripe.cancel("pi_1") == :ok
      assert Stripe.capture("pi_1", 1_200) == :ok

      assert_received {:asked, "POST", _, _, first}
      assert_received {:asked, "POST", _, _, second}

      refute Plug.Conn.get_req_header(first, "idempotency-key") ==
               Plug.Conn.get_req_header(second, "idempotency-key")

      assert_received {:asked, "POST", _, %{"amount_to_capture" => "1200"}, _}
    end

    test "an intent already in the wanted state counts as success" do
      wrong = error(400, %{"code" => "payment_intent_unexpected_state"})

      stub([
        on(@cancel, wrong),
        on(@one, reply(200, intent("canceled"))),
        on(@capture, wrong),
        on(@one, reply(200, intent("canceled")))
      ])

      assert Stripe.cancel("pi_1") == :ok
      assert Stripe.capture("pi_1", 1_200) == {:error, "canceled"}
    end

    test "a failure is an answer, not a crash" do
      stub([on(@cancel, error(500, %{})), on(@capture, &Req.Test.transport_error(&1, :timeout))])

      assert Stripe.cancel("pi_1") == {:error, "status_500"}
      assert Stripe.capture("pi_1", 1) == {:error, "connection"}
    end
  end

  test "live holds are the intents still capturable that carry our metadata" do
    stub([
      on(
        @list,
        page([
          intent("requires_capture"),
          intent("canceled", %{"id" => "pi_2"}),
          intent("requires_capture", %{"id" => "pi_3", "metadata" => %{"bidId" => "theirs"}})
        ])
      )
    ])

    assert Stripe.list_holds() == {:ok, [%{id: "pi_1", bid_id: "b-1", auction_id: "a-1"}]}
  end

  test "only test-mode keys start" do
    previous = Application.fetch_env!(:holdfast_ex, :payments)
    Application.put_env(:holdfast_ex, :payments, Stripe)

    on_exit(fn ->
      Application.put_env(:holdfast_ex, :payments, previous)
      Application.put_env(:holdfast_ex, :stripe_secret_key, "sk_test_stubbed")
      Application.delete_env(:holdfast_ex, :stripe_publishable_key)
    end)

    Application.put_env(:holdfast_ex, :stripe_publishable_key, "pk_test_stubbed")
    assert HoldfastEx.Payments.check_config!() == :ok

    # Not a key: only its shape is being refused.
    Application.put_env(:holdfast_ex, :stripe_secret_key, "sk_live_x")
    error = assert_raise ArgumentError, &HoldfastEx.Payments.check_config!/0
    refute error.message =~ "sk_live_x"
  end
end
