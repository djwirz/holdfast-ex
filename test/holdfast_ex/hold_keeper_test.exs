defmodule HoldfastEx.HoldKeeperTest do
  @moduledoc """
  Invariant 4 against the in-memory provider (spec §10), with failing cancels and
  captures, crashes, and holds the log never heard of.
  """

  use HoldfastEx.Test.DBCase

  alias HoldfastEx.HoldKeeper
  alias HoldfastEx.Invariants

  @moduletag :capture_log

  # A retry time that has come. Monotonic time can be negative, so not just 0.
  defp past, do: System.monotonic_time(:millisecond) - 1

  defp bid!(auction, user, amount) do
    {:ok, bid} = Auctions.place_bid(auction, offer(user, amount))
    bid
  end

  defp statuses(auction_id) do
    for %{auction_id: ^auction_id} = intent <- Memory.audit(), into: %{} do
      {intent.id, intent.status}
    end
  end

  defp live(auction_id),
    do: for({id, :held} <- statuses(auction_id), do: id)

  defp assert_no_orphans(auction_id) do
    assert Invariants.no_orphaned_holds(EventStore.load(auction_id), live(auction_id)) == []
    assert Invariants.one_intent_per_bid(Memory.audit()) == []
  end

  # Past `ends_at`, and closed by the server's own timer.
  defp close_soon(auction_id),
    do: eventually(fn -> count(auction_id, Event.AuctionClosed) == 1 end)

  test "an outbid hold is canceled and recorded; the current high's stays" do
    auction = open_auction()
    first = bid!(auction, "ann", 500)
    second = bid!(auction, "bob", 600)

    assert HoldKeeper.run() == %{}

    assert statuses(auction) == %{"pi_#{first.id}" => :canceled, "pi_#{second.id}" => :held}
    assert Event.HoldReleased in Enum.map(data(auction), & &1.__struct__)
    assert_no_orphans(auction)
    assert_consistent(auction)

    # Again, and nothing changes.
    version = length(data(auction))
    HoldKeeper.run()
    assert length(data(auction)) == version
  end

  test "a pending bid's hold is never canceled" do
    auction = open_auction()
    Memory.pause()
    task = Task.async(fn -> bid!(auction, "ann", 500) end)
    [bid_id] = eventually(fn -> Memory.waiting() != [] && Memory.waiting() end)

    HoldKeeper.run()
    assert live(auction) == ["pi_#{bid_id}"]

    Memory.release()
    assert Task.await(task).status == :accepted
  end

  test "a failing cancel is tried again, later each time" do
    auction = open_auction()
    first = bid!(auction, "ann", 500)
    bid!(auction, "bob", 600)
    Memory.script_effects(fn :cancel, _ -> {:error, "rate_limited"} end)

    key = {:cancel, "pi_#{first.id}"}
    assert %{^key => {1, retry_at}} = failing = HoldKeeper.run()
    assert retry_at > System.monotonic_time(:millisecond)

    # Not due yet: not asked, and still remembered.
    Memory.script_effects(fn _, _ -> raise "asked too soon" end)
    assert HoldKeeper.run(Memory, failing) == failing

    Memory.script_effects(fn _, _ -> {:error, "rate_limited"} end)
    assert %{^key => {2, _}} = HoldKeeper.run(Memory, %{key => {1, past()}})

    Memory.script_effects(fn _, _ -> :ok end)
    assert HoldKeeper.run(Memory, %{key => {2, past()}}) == %{}
    assert_no_orphans(auction)
  end

  test "a hold the log never recorded, for a bid it has resolved, is canceled" do
    auction = open_auction()
    bid = bid!(auction, "ann", 500)
    Memory.place_hold(%{id: "pi_second", bid_id: bid.id, auction_id: auction})
    Memory.place_hold(%{id: "pi_unknown", bid_id: "no-such-bid", auction_id: auction})

    HoldKeeper.run()

    assert live(auction) == ["pi_#{bid.id}"]
  end

  test "holds of auctions that aren't ours are left alone" do
    for auction <- [Ecto.UUID.generate(), "not-a-uuid"] do
      Memory.place_hold(%{id: "pi_#{auction}", bid_id: "theirs", auction_id: auction})
      HoldKeeper.run()
      assert live(auction) == ["pi_#{auction}"]
    end
  end

  test "the winner is captured once, and the rest released" do
    auction = open_auction(700)
    first = bid!(auction, "ann", 500)
    winner = bid!(auction, "bob", 600)
    close_soon(auction)

    HoldKeeper.run()
    HoldKeeper.run()

    assert statuses(auction) == %{"pi_#{first.id}" => :canceled, "pi_#{winner.id}" => :captured}
    assert count(auction, Event.CaptureSucceeded) == 1
    assert {:ok, view} = Auctions.view(auction)
    assert view.captured?
    assert_no_orphans(auction)
    assert_consistent(auction)
  end

  test "a failing capture is recorded once per reason, and the hold is kept" do
    auction = open_auction(500)
    winner = bid!(auction, "ann", 500)
    close_soon(auction)
    Memory.script_effects(fn :capture, _ -> {:error, "card_declined"} end)

    key = {:capture, "pi_#{winner.id}"}
    assert %{^key => {1, _}} = HoldKeeper.run()
    assert %{^key => {2, _}} = HoldKeeper.run(Memory, %{key => {1, past()}})

    assert count(auction, Event.CaptureFailed) == 1
    assert live(auction) == ["pi_#{winner.id}"]

    Memory.script_effects(fn _, _ -> :ok end)
    assert HoldKeeper.run(Memory, %{key => {2, past()}}) == %{}
    assert count(auction, Event.CaptureSucceeded) == 1
  end

  test "a capture that happened but was never recorded is recorded by the next pass" do
    auction = open_auction(500)
    winner = bid!(auction, "ann", 500)
    close_soon(auction)
    # As if the node died between the provider's answer and the append.
    :ok = Memory.capture("pi_#{winner.id}", 500)

    HoldKeeper.run()

    assert count(auction, Event.CaptureSucceeded) == 1
  end

  test "a bid in flight at the close is lost and its hold canceled" do
    auction = open_auction(500)
    Memory.pause()
    task = Task.async(fn -> bid!(auction, "ann", 500) end)
    close_soon(auction)
    Memory.release()
    assert Task.await(task).status in [:pending, :lost]
    eventually(fn -> count(auction, Event.BidLost) == 1 end)

    HoldKeeper.run()

    assert live(auction) == []
    assert_no_orphans(auction)
  end

  test "as a process, a nudge leads to a pass without blocking the caller" do
    auction = open_auction()
    first = bid!(auction, "ann", 500)
    bid!(auction, "bob", 600)
    keeper = start_supervised!({HoldKeeper, interval_ms: nil, nudge_ms: 10, payments: Memory})

    HoldKeeper.nudge(keeper)

    eventually(fn -> statuses(auction)["pi_#{first.id}"] == :canceled end)
    eventually(fn -> count(auction, Event.HoldReleased) == 1 end)
  end

  test "as a process, it runs at start and again on its interval" do
    auction = open_auction()
    first = bid!(auction, "ann", 500)
    start_supervised!({HoldKeeper, interval_ms: 20, payments: Memory})

    bid!(auction, "bob", 600)

    eventually(fn -> statuses(auction)["pi_#{first.id}"] == :canceled end)
    eventually(fn -> count(auction, Event.HoldReleased) == 1 end)
  end
end
