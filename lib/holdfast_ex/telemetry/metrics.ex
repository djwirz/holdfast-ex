defmodule HoldfastEx.Metrics do
  @moduledoc """
  The numbers of spec §8, from the app's own `:telemetry` events to OpenTelemetry
  instruments. With no exporter configured they cost a few ETS writes.

  Counters and histograms are recorded by telemetry handlers, which run in the
  process that emitted the event. Gauges are callbacks the SDK runs when it
  exports: they read an ETS table this process owns, or ask the gate. The pending
  bids are counted from the log on an interval, so an export never waits on the
  database.

  Options: `:interval_ms` (how often the log is asked, `nil` never by itself).
  """

  use GenServer

  require Logger
  require OpenTelemetryAPIExperimental.Counter, as: Counter
  require OpenTelemetryAPIExperimental.Histogram, as: Histogram
  require OpenTelemetryAPIExperimental.ObservableGauge, as: Gauge

  alias HoldfastEx.Event
  alias HoldfastEx.EventStore
  alias HoldfastEx.StripeGate

  @events [
    [:holdfast_ex, :bid, :resolved],
    [:holdfast_ex, :authorize, :stop],
    [:holdfast_ex, :gate, :granted],
    [:holdfast_ex, :auction, :replay],
    [:holdfast_ex, :hold_keeper, :listed],
    [:holdfast_ex, :hold_keeper, :pass]
  ]

  # Gauges: {name, description}. The names carry their own units.
  @gauges [
    holdfast_holds_unwanted: "Live holds at the provider that shouldn't be",
    holdfast_holds_unwanted_oldest_seconds: "How long the oldest of those has been seen",
    holdfast_holds_list_age_seconds: "Since HoldKeeper last got the provider's list",
    holdfast_capture_failures: "Most failures in a row of any winner's capture",
    holdfast_gate_safety_wait_seconds: "Longest wait of a queued safety call",
    holdfast_bids_pending: "Bids placed with no outcome",
    holdfast_bids_pending_oldest_seconds: "Age of the oldest of those",
    holdfast_vm_memory_bytes: "Memory the Erlang VM has allocated"
  ]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Counts the pending bids now, in the caller."
  def sample do
    {count, oldest} = EventStore.pending_bids()
    true = :ets.insert(__MODULE__, [{:pending, count}, {:pending_oldest, oldest}])
    :ok
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("couldn't count pending bids: #{Exception.message(error)}")
  end

  @doc """
  Logs what was just appended, with its ids, and counts bid outcomes. Called only
  after the commit, so neither runs ahead of the log.
  """
  def appended(auction_id, events), do: Enum.each(events, &appended_event(auction_id, &1))

  defp appended_event(auction_id, %Event{seq: seq, data: %type{} = data}) do
    metadata =
      [auction_id: auction_id, seq: seq] ++
        for key <- [:bid_id, :payment_intent_id], value = Map.get(data, key), do: {key, value}

    name = type |> Module.split() |> List.last() |> Macro.underscore()
    Logger.info("appended #{name}", metadata)

    case outcome(data) do
      nil ->
        :ok

      {outcome, reason} ->
        meta = %{outcome: outcome, reason: reason}
        :telemetry.execute([:holdfast_ex, :bid, :resolved], %{count: 1}, meta)
    end
  end

  defp outcome(%Event.BidAccepted{}), do: {"accepted", ""}
  defp outcome(%Event.BidRejected{reason: reason}), do: {"rejected", reason_label(reason)}
  defp outcome(%Event.BidLost{reason: reason}), do: {"lost", reason_label(reason)}
  defp outcome(_other), do: nil

  defp reason_label({:code, code}), do: code
  defp reason_label(reason), do: to_string(reason)

  # -- the process -------------------------------------------------------------

  @impl true
  def init(opts) do
    _ = :ets.new(__MODULE__, [:named_table, :public])
    true = :ets.insert(__MODULE__, {:listed_at, now()})
    create_instruments()
    _ = :telemetry.detach(__MODULE__)
    :ok = :telemetry.attach_many(__MODULE__, @events, &__MODULE__.handle_event/4, nil)
    state = %{interval: opts[:interval_ms]}
    if state.interval, do: {:ok, state, {:continue, :sample}}, else: {:ok, state}
  end

  @impl true
  def handle_continue(:sample, state), do: {:noreply, sample_again(state)}

  @impl true
  def handle_info(:sample, state), do: {:noreply, sample_again(state)}

  defp sample_again(state) do
    _ = sample()
    _ = Process.send_after(self(), :sample, state.interval)
    state
  end

  defp create_instruments do
    _ = Counter.create(:holdfast_bids, %{description: "Bids by outcome and reason"})
    _ = Counter.create(:holdfast_gate_turns, %{description: "Provider calls let through"})

    _ =
      Histogram.create(:holdfast_authorize_duration_milliseconds, %{
        description: "One authorization, the wait for the gate included"
      })

    _ =
      Histogram.create(:holdfast_gate_wait_milliseconds, %{
        description: "Time queued for a turn at the gate"
      })

    _ =
      Histogram.create(:holdfast_replay_duration_milliseconds, %{
        description: "Reading and folding an auction's log at server start"
      })

    Enum.each(@gauges, fn {name, description} ->
      _ = Gauge.create(name, &__MODULE__.observe/1, name, %{description: description})
    end)
  end

  # -- handlers ----------------------------------------------------------------

  # telemetry drops a handler that raises, so these only record.
  @doc false
  def handle_event([:holdfast_ex, :bid, :resolved], %{count: count}, meta, _config),
    do: Counter.add(:holdfast_bids, count, Map.take(meta, [:outcome, :reason]))

  def handle_event([:holdfast_ex, :authorize, :stop], %{duration_ms: ms}, meta, _config),
    do: Histogram.record(:holdfast_authorize_duration_milliseconds, ms, Map.take(meta, [:result]))

  def handle_event([:holdfast_ex, :gate, :granted], %{wait_ms: ms}, %{class: class}, _config) do
    attributes = %{class: Atom.to_string(class)}
    Counter.add(:holdfast_gate_turns, 1, attributes)
    Histogram.record(:holdfast_gate_wait_milliseconds, ms, attributes)
  end

  def handle_event([:holdfast_ex, :auction, :replay], %{duration_ms: ms}, _meta, _config),
    do: Histogram.record(:holdfast_replay_duration_milliseconds, ms, %{})

  # Each unwanted hold keeps the time it was first seen, until a list lacks it.
  def handle_event([:holdfast_ex, :hold_keeper, :listed], _measurements, meta, _config) do
    now = now()
    unwanted = MapSet.new(meta.unwanted)

    for [id] <- :ets.match(__MODULE__, {{:unwanted, :"$1"}, :_}),
        not MapSet.member?(unwanted, id) do
      :ets.delete(__MODULE__, {:unwanted, id})
    end

    Enum.each(unwanted, &:ets.insert_new(__MODULE__, {{:unwanted, &1}, now}))
    :ets.insert(__MODULE__, {:listed_at, now})
  end

  def handle_event([:holdfast_ex, :hold_keeper, :pass], measurements, _meta, _config),
    do: :ets.insert(__MODULE__, {:capture_failures, measurements.capture_failures})

  # -- gauges ------------------------------------------------------------------

  @doc false
  def observe(:holdfast_vm_memory_bytes), do: [{:erlang.memory(:total), %{}}]

  def observe(:holdfast_gate_safety_wait_seconds) do
    for {class, ms} <- StripeGate.waiting(StripeGate, 1_000) do
      {ms / 1_000, %{class: Atom.to_string(class)}}
    end
  catch
    :exit, _reason -> []
  end

  def observe(:holdfast_holds_unwanted), do: [{length(unwanted_since()), %{}}]

  def observe(:holdfast_holds_unwanted_oldest_seconds) do
    now = now()
    oldest = unwanted_since() |> Enum.min(fn -> now end)
    [{(now - oldest) / 1_000, %{}}]
  end

  def observe(:holdfast_holds_list_age_seconds),
    do: [{(now() - read(:listed_at, now())) / 1_000, %{}}]

  def observe(:holdfast_capture_failures), do: [{read(:capture_failures, 0), %{}}]
  def observe(:holdfast_bids_pending), do: [{read(:pending, 0), %{}}]
  def observe(:holdfast_bids_pending_oldest_seconds), do: [{read(:pending_oldest, 0.0), %{}}]

  defp unwanted_since,
    do: __MODULE__ |> :ets.match({{:unwanted, :_}, :"$1"}) |> Enum.map(&hd/1)

  defp read(key, default) do
    case :ets.lookup(__MODULE__, key) do
      [{_, value}] -> value
      [] -> default
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
