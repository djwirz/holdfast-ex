defmodule Mix.Tasks.Holdfast.Check do
  @shortdoc "Checks the invariants over one auction's log"
  @moduledoc """
  Waits for an auction to close with no bid pending, then applies the invariants
  (spec §7) to its log. Fails on a violation, or if nothing was accepted.

      mix holdfast.check AUCTION_ID --wait 60 --fake http://localhost:4010

  With `--fake`, it also waits for the winner's capture and for stray holds to be
  released, then checks invariant 4, one intent per bid (invariant 5) and the
  capture against the payment fake's own record (`GET /audit`). An auction that
  doesn't get there in time fails.
  """

  use Mix.Task

  alias HoldfastEx.Event
  alias HoldfastEx.EventStore
  alias HoldfastEx.Invariants
  alias HoldfastEx.Payments.HttpFake

  @impl true
  def run(args) do
    {options, [id], []} = OptionParser.parse(args, strict: [wait: :integer, fake: :string])
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:req)
    deadline = System.monotonic_time(:second) + Keyword.get(options, :wait, 60)
    fake = options[:fake]

    {:ok, {events, intents}, _} =
      Ecto.Migrator.with_repo(HoldfastEx.Repo, fn _ -> settled(id, fake, deadline) end)

    count = fn module -> Enum.count(events, &is_struct(&1.data, module)) end

    Mix.shell().info(
      "events: #{length(events)}, bids: #{count.(Event.BidPlaced)}, " <>
        "accepted: #{count.(Event.BidAccepted)}, rejected: #{count.(Event.BidRejected)}, " <>
        "lost: #{count.(Event.BidLost)}, released: #{count.(Event.HoldReleased)}"
    )

    if intents do
      by_status = Enum.frequencies_by(intents, & &1.status)
      Mix.shell().info("intents at the provider: #{length(intents)} #{inspect(by_status)}")
    end

    violations = Invariants.check(events) ++ provider_violations(events, intents)
    Enum.each(violations, &Mix.shell().error(inspect(&1)))

    cond do
      violations != [] -> Mix.raise("#{length(violations)} invariant violations")
      count.(Event.BidAccepted) == 0 -> Mix.raise("nothing was accepted")
      intents -> Mix.shell().info("invariants 1 to 5 hold, and the winner is captured")
      true -> Mix.shell().info("invariants 1, 2, 3 and 5 hold")
    end
  end

  # Idle: closed, and every bid placed has its outcome. With a provider, HoldKeeper
  # has also caught up; if it never does, what is left is reported as violations.
  defp settled(id, fake, deadline) do
    events = EventStore.load(id)
    intents = fake && intents(fake, id)
    late? = System.monotonic_time(:second) > deadline
    count = fn modules -> Enum.count(events, &(&1.data.__struct__ in modules)) end
    outcomes = [Event.BidAccepted, Event.BidRejected, Event.BidLost]

    idle? =
      count.([Event.AuctionClosed]) == 1 and count.([Event.BidPlaced]) == count.(outcomes)

    cond do
      idle? and (provider_violations(events, intents) == [] or late?) ->
        {events, intents}

      late? ->
        Mix.raise("the auction didn't settle in time")

      true ->
        Process.sleep(500)
        settled(id, fake, deadline)
    end
  end

  defp intents(fake, auction_id) do
    %{status: 200, body: body} = Req.get!(String.trim_trailing(fake, "/") <> "/audit")
    Enum.filter(HttpFake.intents(body), &(&1.auction_id == auction_id))
  end

  defp provider_violations(_events, nil), do: []

  defp provider_violations(events, intents) do
    live = for %{status: :held, id: id} <- intents, do: id

    Invariants.no_orphaned_holds(events, live) ++
      Invariants.one_intent_per_bid(intents) ++ uncaptured(events, intents)
  end

  # The winner's hold was captured, at the provider and in the log.
  defp uncaptured(events, intents) do
    winner =
      Enum.find_value(events, fn
        %{data: %Event.AuctionClosed{winner_bid_id: id}} -> id
        _ -> nil
      end)

    captured? = Enum.any?(events, &is_struct(&1.data, Event.CaptureSucceeded))
    at_provider? = Enum.any?(intents, &(&1.bid_id == winner and &1.status == :captured))

    if winner && not (captured? and at_provider?),
      do: [%{invariant: 4, seq: nil, message: "the winner #{winner} isn't captured"}],
      else: []
  end
end
