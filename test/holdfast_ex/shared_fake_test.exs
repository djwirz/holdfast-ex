defmodule HoldfastEx.SharedFakeTest do
  @moduledoc """
  The `HttpFake` adapter against Holdfast's shared fake, run as a black box with
  the failures it can inject over HTTP (spec §10).

  Needs the pinned Holdfast (`scripts/fetch-page.sh --no-build`) and Node 26:

      fnm exec --using 26 mix test --only shared_fake
  """

  use HoldfastEx.Test.DBCase, async: false

  alias HoldfastEx.HoldKeeper
  alias HoldfastEx.Invariants
  alias HoldfastEx.Payments.HttpFake

  @moduletag :shared_fake
  @moduletag :capture_log

  @script Path.expand("../../vendor/holdfast/server/src/payments/fake-server.ts", __DIR__)

  # Starts a fake with these FAKE_* settings, and points the adapter at it.
  defp start_fake(settings \\ %{}) do
    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)

    env =
      for {name, value} <- Map.put(settings, "FAKE_PORT", "#{port}"),
          do: {String.to_charlist(name), String.to_charlist(value)}

    node = System.find_executable("node") || flunk("node isn't on the PATH")

    process =
      Port.open({:spawn_executable, node}, [
        :binary,
        :stderr_to_stdout,
        args: [@script],
        env: env
      ])

    {:os_pid, os_pid} = Port.info(process, :os_pid)
    on_exit(fn -> System.cmd("kill", ["#{os_pid}"]) end)

    receive do
      {^process, {:data, "fake Stripe on" <> _}} -> :ok
    after
      10_000 -> flunk("the fake didn't start (is node 26 or later?)")
    end

    Application.put_env(:holdfast_ex, :fake_payments_url, "http://127.0.0.1:#{port}")
    on_exit(fn -> Application.delete_env(:holdfast_ex, :fake_payments_url) end)
  end

  defp request(bid_id \\ Ecto.UUID.generate()) do
    %{
      auction_id: Ecto.UUID.generate(),
      bid_id: bid_id,
      user_id: "u-1",
      amount: 700,
      placed_at: DateTime.utc_now()
    }
  end

  defp statuses do
    {:ok, intents} = HttpFake.audit()
    Map.new(intents, &{&1.id, &1.status})
  end

  test "one hold per bid, listed while live, then cancelled or captured" do
    start_fake()
    first = request()
    second = request()

    assert {:ok, a, 700} = HttpFake.authorize(first)
    assert HttpFake.authorize(first) == {:ok, a, 700}
    assert {:ok, b, 700} = HttpFake.authorize(second)

    assert {:ok, holds} = HttpFake.list_holds()
    assert %{id: a, bid_id: first.bid_id, auction_id: first.auction_id} in holds

    assert HttpFake.cancel(a) == :ok
    assert HttpFake.cancel(a) == :ok
    assert HttpFake.capture(b, 700) == :ok
    assert HttpFake.capture(b, 700) == :ok
    assert statuses() == %{a => :canceled, b => :captured}
    assert HttpFake.list_holds() == {:ok, []}
    assert HttpFake.capture(a, 700) == {:error, "cannot_capture_canceled"}
  end

  test "a decline is final" do
    start_fake(%{"FAKE_DECLINE_RATE" => "1"})
    assert HttpFake.authorize(request()) == {:error, "card_declined"}
  end

  test "a lost response is transient, and asking again finds the one hold" do
    start_fake(%{"FAKE_LOST_RESPONSE_RATE" => "1"})
    bid = request()

    assert HttpFake.authorize(bid) == {:transient, :unavailable}
    assert {:ok, intent, 700} = HttpFake.authorize(bid)
    assert statuses() == %{intent => :held}
  end

  test "a server error comes back as a hold or a processing error" do
    start_fake(%{"FAKE_SERVER_ERROR_EVERY" => "1"})

    for _ <- 1..10 do
      assert match?({:ok, _, 700}, result = HttpFake.authorize(request())) or
               result == {:error, :processing_error}
    end
  end

  test "failing cancels and captures say why" do
    start_fake(%{"FAKE_CANCEL_FAULT_RATE" => "1", "FAKE_CAPTURE_FAIL" => "permanent"})
    {:ok, intent, _} = HttpFake.authorize(request())

    assert HttpFake.cancel(intent) == {:error, "rate_limited"}
    assert HttpFake.capture(intent, 700) == {:error, "drill: capture refused"}
  end

  test "an unreachable fake is transient" do
    Application.put_env(:holdfast_ex, :fake_payments_url, "http://127.0.0.1:1")
    on_exit(fn -> Application.delete_env(:holdfast_ex, :fake_payments_url) end)

    assert HttpFake.authorize(request()) == {:transient, :connection}
    assert HttpFake.cancel("pi") == {:error, "connection"}
    assert HttpFake.list_holds() == {:error, "connection"}
  end

  test "an auction over the fake leaves only the winner's hold, captured" do
    start_fake(%{"FAKE_LOST_RESPONSE_RATE" => "0.3"})
    auction = open_auction(1_500, payments: HttpFake)

    for n <- 0..5 do
      {:ok, _} = Auctions.place_bid(auction, offer("user-#{n}", 500 + n * 100))
    end

    eventually(fn -> count(auction, Event.AuctionClosed) == 1 end)
    HoldKeeper.run(HttpFake)

    {:ok, intents} = HttpFake.audit()
    assert Enum.count(intents, &(&1.status == :captured)) == 1
    assert Invariants.no_orphaned_holds(EventStore.load(auction), held(intents)) == []
    assert Invariants.one_intent_per_bid(intents) == []
    assert_consistent(auction)
  end

  defp held(intents), do: for(%{status: :held, id: id} <- intents, do: id)
end
