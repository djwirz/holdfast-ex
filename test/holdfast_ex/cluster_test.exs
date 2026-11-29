defmodule HoldfastEx.ClusterTest do
  @moduledoc """
  Two real nodes (spec §10, ADR 0019): one owner per auction, bids and streams
  through either node, a split with two writers, and a node that dies.

  Opt-in locally (`mix test --only cluster`), because it needs Erlang
  distribution. CI runs it on every PR.
  """

  use HoldfastEx.Test.DBCase, async: false

  import HoldfastEx.Test.HTTP

  alias HoldfastEx.Snapshots
  alias HoldfastEx.Sweep
  alias HoldfastEx.Test.Peers
  alias HoldfastEx.Test.Spans
  alias HoldfastEx.Trace

  @moduletag :cluster
  @moduletag :capture_log
  @moduletag timeout: 60_000

  setup tags do
    %{peer: Peers.start(provider: Map.get(tags, :provider, :shared))}
  end

  defp on(peer, module, function, args), do: Peers.call(peer, module, function, args)

  defp peer_whereis(peer, auction_id), do: on(peer, Auctions, :whereis, [auction_id])

  test "one owner for both nodes, and a bid through either", %{peer: peer} do
    auction = open_auction()
    owner = server(auction)

    assert on(peer, Auctions, :ensure_started, [auction]) == :ok
    assert peer_whereis(peer, auction) == owner

    assert {:ok, %{status: :accepted}} =
             on(peer, Auctions, :place_bid, [auction, offer("ann", 500)])

    assert {:ok, %{status: :accepted}} = Auctions.place_bid(auction, offer("bob", 600))
    assert_consistent(auction)
  end

  test "a stream on the other node hears the owner's accepts", %{peer: peer} do
    auction = open_auction()
    _ = server(auction)

    stream = open_stream(peer.base, auction)
    assert {%{event: "snapshot"}, stream} = next_event(stream)

    {:ok, _} = Auctions.place_bid(auction, offer("ann", 500))

    assert {%{event: "bid.accepted", data: %{"amount" => 500}}, _} = next_event(stream)
  end

  test "one trace crosses both nodes: a bid on one, the owner and a stream", %{peer: peer} do
    auction = open_auction()
    _ = server(auction)
    stream = open_stream(peer.base, auction)
    assert {%{event: "snapshot"}, stream} = next_event(stream)
    Spans.collect()
    :ok = Peers.collect_spans(peer)

    # The bid comes in on the peer; this node owns the auction.
    Trace.root("bid", %{}, fn ->
      on(peer, Spans, :bid_in, [Trace.context(), auction, offer("ann", 500)])
    end)

    assert {%{event: "bid.accepted"}, _} = next_event(stream)
    spans = Spans.drain()
    assert [_one_trace] = spans |> Enum.map(& &1.trace) |> Enum.uniq()

    assert Spans.path(spans, Spans.one(spans, "sse.write")) ==
             ~w(sse.write auction.publish auction.decide_outcome auction.place_bid auction.call bid)
  end

  test "the other node's copy follows the owner, and heals after a lost message", %{peer: peer} do
    auction = open_auction()
    _ = server(auction)
    {:ok, stale} = on(peer, Auctions, :view, [auction])

    {:ok, _} = Auctions.place_bid(auction, offer("ann", 500))
    eventually(fn -> on(peer, Snapshots, :get, [auction]).high != nil end)

    # As if the node had never heard of it.
    on(peer, Snapshots, :delete, [auction])
    on(peer, Snapshots, :put, [stale])

    eventually(fn -> on(peer, Snapshots, :get, [auction]).high != nil end)

    # And an old view arriving late changes nothing.
    on(peer, Snapshots, :put, [stale])
    assert on(peer, Snapshots, :get, [auction]).high != nil
  end

  @tag provider: :own
  test "a split makes two writers, one wins each seq, and healing leaves one", %{peer: peer} do
    auction = open_auction()
    ours = server(auction)
    {:ok, _} = Auctions.place_bid(auction, offer("ann", 500))

    Peers.split(peer)

    # Neither can see the other, so the peer starts its own.
    assert on(peer, Auctions, :ensure_started, [auction]) == :ok
    theirs = peer_whereis(peer, auction)
    assert node(theirs) == peer.node and Auctions.whereis(auction) == ours

    # Bids on both sides. Whoever is behind loses its seq, replays and tries again.
    for n <- 1..4 do
      amount = 500 + n * 200

      assert {:ok, a} = on(peer, Auctions, :place_bid, [auction, offer("bob", amount)])
      assert {:ok, b} = Auctions.place_bid(auction, offer("cat", amount + 100))
      assert a.status != :pending and b.status != :pending
    end

    assert_consistent(auction)

    Peers.connect(peer)

    eventually(fn ->
      owner = Auctions.whereis(auction)

      owner != nil and peer_whereis(peer, auction) == owner and
        length(Peers.local_servers(auction)) +
          length(on(peer, Peers, :local_servers, [auction])) == 1
    end)

    assert {:ok, %{status: :accepted}} = Auctions.place_bid(auction, offer("dan", 5_000))
    # Every accepted bid's hold exists, on one side or the other, and no bid has
    # two different ones.
    holds = Map.merge(Memory.holds(), on(peer, Memory, :holds, []))

    for %Event.HoldAuthorized{} = held <- data(auction) do
      assert holds[held.bid_id] == held.payment_intent_id
    end

    assert_consistent(auction)
  end

  test "the owner's node dies with a bid pending: no accepted bid lost, one hold", %{peer: peer} do
    {:ok, auction} = Auctions.record(params())
    assert on(peer, Auctions, :ensure_started, [auction]) == :ok
    assert node(Auctions.whereis(auction)) == peer.node

    {:ok, %{status: :accepted, id: first}} = Auctions.place_bid(auction, offer("ann", 500))

    Memory.pause()

    {:ok, %{status: :pending, id: second}} =
      Auctions.place_bid(auction, offer("bob", 600), deadline_ms: 20)

    Peers.kill(peer)
    Sweep.run()
    eventually(fn -> Memory.calls(second) >= 2 end)
    Memory.release()

    eventually(fn -> Auctions.get_bid(auction, second).status == :accepted end)
    assert Auctions.get_bid(auction, first).status == :accepted
    assert node(Auctions.whereis(auction)) == node()
    assert map_size(Memory.holds()) == 2
    assert_consistent(auction)
  end
end
