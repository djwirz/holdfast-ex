defmodule HoldfastEx.StripeHTTPTest do
  @moduledoc """
  The routes that arrive with Stripe (spec §6): card setup and the signed
  webhook, with Stripe stubbed.
  """

  use HoldfastEx.Test.DBCase, async: false

  import HoldfastEx.Test.HTTP

  alias HoldfastEx.Accounts
  alias HoldfastEx.Payments
  alias HoldfastEx.Web.StripeSignature

  @moduletag capture_log: true

  @secret "whsec_test_only"

  setup do
    settings = [
      payments: Payments.Stripe,
      stripe_publishable_key: "pk_test_stubbed",
      stripe_webhook_secret: @secret,
      stripe_req_options: [plug: {Req.Test, __MODULE__}]
    ]

    previous = Application.get_all_env(:holdfast_ex)
    Enum.each(settings, fn {key, value} -> Application.put_env(:holdfast_ex, key, value) end)

    on_exit(fn ->
      for {key, _} <- settings do
        case Keyword.fetch(previous, key) do
          {:ok, value} -> Application.put_env(:holdfast_ex, key, value)
          :error -> Application.delete_env(:holdfast_ex, key)
        end
      end
    end)

    # The requests to Stripe come from the web server's processes.
    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Req.Test.set_req_test_to_private() end)
    %{base: start_server()}
  end

  # A Stripe that makes a customer and a SetupIntent, which `setup` describes.
  defp stripe(setup \\ %{}) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test, {:stripe, conn.method, conn.request_path})

      case {conn.method, conn.request_path} do
        {"POST", "/v1/customers"} ->
          Req.Test.json(conn, %{"id" => "cus_9"})

        {"POST", "/v1/setup_intents"} ->
          Req.Test.json(conn, %{"client_secret" => "seti_9_secret_x"})

        {"GET", "/v1/setup_intents/seti_9"} ->
          intent = %{"status" => "succeeded", "customer" => "cus_9", "payment_method" => "pm_9"}
          Req.Test.json(conn, Map.merge(intent, setup))
      end
    end)
  end

  defp me(base, cookie), do: request(base, :get, "/api/me", cookie: cookie).json

  defp finish(base, cookie, id),
    do: request(base, :post, "/api/me/card", cookie: cookie, body: %{setupIntentId: id})

  test "config and me ask for a card", %{base: base} do
    config = request(base, :get, "/api/config").json
    assert config["cardRequired"] and config["stripePublishableKey"] == "pk_test_stubbed"

    cookie = sign_in(base, "ann")
    assert %{"hasCard" => false, "cardRequired" => true} = me(base, cookie)
  end

  test "card setup makes one customer and saves the card Stripe reports", %{base: base} do
    stripe()
    cookie = sign_in(base, "ann")

    for _ <- 1..2 do
      response = request(base, :post, "/api/me/card/setup", cookie: cookie)
      assert {response.status, response.json} == {200, %{"clientSecret" => "seti_9_secret_x"}}
    end

    assert_received {:stripe, "POST", "/v1/customers"}
    refute_received {:stripe, "POST", "/v1/customers"}

    response = finish(base, cookie, "seti_9")
    assert {response.status, response.json} == {200, %{"hasCard" => true}}
    assert me(base, cookie)["hasCard"]

    %{rows: [[user_id]]} = HoldfastEx.Repo.query!("SELECT id FROM users")

    assert Accounts.saved_card(Ecto.UUID.load!(user_id)) ==
             %{customer_id: "cus_9", payment_method_id: "pm_9"}
  end

  test "422 unless Stripe says it succeeded for this user", %{base: base} do
    cookie = sign_in(base, "ann")

    # Never started: no customer, so Stripe isn't even asked.
    stripe()
    assert finish(base, cookie, "seti_9").status == 422

    assert request(base, :post, "/api/me/card/setup", cookie: cookie).status == 200

    for wrong <- [%{"customer" => "cus_other"}, %{"status" => "requires_action"}] do
      stripe(wrong)
      assert finish(base, cookie, "seti_9").json["error"] == "card_not_saved"
    end

    assert finish(base, cookie, "../customers/cus_9").status == 422
    assert request(base, :post, "/api/me/card", cookie: cookie, body: %{}).status == 400
    refute me(base, cookie)["hasCard"]
  end

  test "401 signed out, and 503 when Stripe can't be reached", %{base: base} do
    assert request(base, :post, "/api/me/card/setup").status == 401

    Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :econnrefused))
    cookie = sign_in(base, "ann")
    assert request(base, :post, "/api/me/card/setup", cookie: cookie).status == 503
  end

  # -- the webhook -----------------------------------------------------------

  # Signed by us, the way Stripe's docs describe it.
  defp deliver(base, body, opts \\ []) do
    time = Integer.to_string(System.os_time(:second) - Keyword.get(opts, :age, 0))
    secret = Keyword.get(opts, :secret, @secret)
    signature = "t=#{time},v1=#{StripeSignature.sign(time, body, secret)}"

    request(base, :post, "/api/stripe/webhook",
      origin: nil,
      headers: [{"stripe-signature", signature}],
      body: {:raw, body}
    )
  end

  defp event(id, auction_id) do
    JSON.encode!(%{
      id: id,
      type: "payment_intent.amount_capturable_updated",
      data: %{object: %{metadata: %{holdfast_ex_auction_id: auction_id}}}
    })
  end

  test "a signed event is recorded once and starts the auction's server", %{base: base} do
    {:ok, auction} = Auctions.record(params())
    assert Auctions.whereis(auction) == nil

    response = deliver(base, event("evt_1", auction))
    assert {response.status, response.json} == {200, %{"received" => true}}
    assert Auctions.whereis(auction)

    stop_auctions()
    assert deliver(base, event("evt_1", auction)).status == 200
    assert Auctions.whereis(auction) == nil
    assert %{rows: [[1]]} = HoldfastEx.Repo.query!("SELECT count(*) FROM stripe_events")
  end

  test "400 for a bad, old or missing signature", %{base: base} do
    body = event("evt_2", Ecto.UUID.generate())

    assert deliver(base, body, secret: "whsec_other").status == 400
    assert deliver(base, body, age: 600).status == 400

    assert request(base, :post, "/api/stripe/webhook", origin: nil, body: {:raw, body}).status ==
             400

    assert %{rows: [[0]]} = HoldfastEx.Repo.query!("SELECT count(*) FROM stripe_events")
  end

  test "the signature matches one computed by openssl" do
    # printf '1700000000.{}' | openssl dgst -sha256 -hmac whsec_test_only
    expected = "13981c9991748cad934eefa3298d3d8aa84bbb2998691fc5813704fae8e03c8b"
    assert StripeSignature.sign("1700000000", "{}", @secret) == expected
    header = "t=1700000000,v0=ignored,v1=00,v1=#{expected}"

    assert StripeSignature.valid?(header, "{}", @secret, 1_700_000_100)
    refute StripeSignature.valid?(header, "{ }", @secret, 1_700_000_100)
    refute StripeSignature.valid?("v1=#{expected}", "{}", @secret, 1_700_000_100)
  end
end
