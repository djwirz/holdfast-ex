defmodule HoldfastEx.StripeGate do
  @moduledoc """
  The one way out to the payment provider (ADR 0008): a process per node holding
  a `HoldfastEx.StripeGate.Bucket` and two queues.

  A caller asks for a turn, makes its own call, and gives the turn back, so the
  gate never waits on the network. Safety calls are served before bids, and part
  of the budget is theirs alone. The caller is monitored: one that dies gives its
  turn back too.

  Options are the bucket's, with `:name`.
  """

  use GenServer

  alias HoldfastEx.StripeGate.Bucket

  @type class :: :authorize | :card | :cancel | :capture | :list

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc """
  One node's share of the account's settings, when `nodes` gates spend it (ADR
  0008, decisions log Q10): the rate, and also the burst, the slots and the
  reserves, so that together they send no more in a second (burst plus rate) than
  one node would. Each keeps at least one reserved token and slot and room for a
  bid; where those floors take more than an even part of the burst, the rate gives
  it back. With too many nodes there is no rate left, and the gate refuses to start.
  """
  @spec share(keyword(), pos_integer()) :: keyword()
  def share(opts, 1), do: opts

  def share(opts, nodes) do
    part = fn option -> div(Keyword.fetch!(opts, option), nodes) end
    reserve_tokens = max(part.(:reserve_tokens), 1)
    reserve_in_flight = max(part.(:reserve_in_flight), 1)
    rate = Keyword.fetch!(opts, :rate)
    burst = max(part.(:burst), reserve_tokens + 1)
    in_a_second = rate + Keyword.fetch!(opts, :burst)

    Keyword.merge(opts,
      rate: min(rate / nodes, (in_a_second - nodes * burst) / nodes),
      burst: burst,
      max_in_flight: max(part.(:max_in_flight), reserve_in_flight + 1),
      reserve_tokens: reserve_tokens,
      reserve_in_flight: reserve_in_flight
    )
  end

  @doc "Runs `fun` in the calling process when it is this call's turn."
  @spec run(GenServer.server(), class(), (-> result)) :: result when result: var
  def run(gate \\ __MODULE__, class, fun) do
    ref = GenServer.call(gate, {:acquire, kind(class)}, :infinity)

    try do
      fun.()
    after
      GenServer.cast(gate, {:release, ref})
    end
  end

  @doc "The provider answered `429`."
  @spec throttle(GenServer.server()) :: :ok
  def throttle(gate \\ __MODULE__), do: GenServer.cast(gate, :throttle)

  defp kind(class) when class in [:cancel, :capture, :list], do: :safety
  defp kind(class) when class in [:authorize, :card], do: :bid

  @impl true
  def init(opts) do
    {:ok,
     %{
       bucket: Bucket.new(opts, now()),
       queues: %{safety: :queue.new(), bid: :queue.new()},
       # monitor ref => :holding, or {kind, from} while queued
       callers: %{},
       timer: nil
     }}
  end

  @impl true
  def handle_call({:acquire, kind}, {pid, _} = from, state) do
    ref = Process.monitor(pid)
    state = put_in(state.callers[ref], {kind, from})
    state = update_in(state.queues[kind], &:queue.in(ref, &1))
    {:noreply, dispatch(state)}
  end

  @impl true
  def handle_cast({:release, ref}, state) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> finish(ref) |> dispatch()}
  end

  def handle_cast(:throttle, state),
    do: {:noreply, %{state | bucket: Bucket.throttle(state.bucket, now())}}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, state |> finish(ref) |> dispatch()}

  def handle_info(:tick, state), do: {:noreply, dispatch(%{state | timer: nil})}

  # A queued caller that died is dropped when its turn comes up.
  defp finish(state, ref) do
    case Map.pop(state.callers, ref) do
      {:holding, callers} -> %{state | callers: callers, bucket: Bucket.release(state.bucket)}
      {_queued_or_gone, callers} -> %{state | callers: callers}
    end
  end

  # Safety first. While one of them waits, bids wait behind it: they need more
  # than it does.
  defp dispatch(state) do
    case serve(state, :safety) do
      {:empty, state} -> state |> serve(:bid) |> elem(1)
      {:blocked, state} -> state
    end
  end

  defp serve(state, kind) do
    case :queue.peek(state.queues[kind]) do
      :empty ->
        {:empty, state}

      {:value, ref} ->
        case state.callers do
          %{^ref => {^kind, from}} -> grant(state, kind, ref, from)
          _gone -> serve(drop(state, kind), kind)
        end
    end
  end

  defp grant(state, kind, ref, from) do
    case Bucket.take(state.bucket, kind, now()) do
      {:ok, bucket} ->
        GenServer.reply(from, ref)
        state = put_in(state.callers[ref], :holding)
        serve(drop(%{state | bucket: bucket}, kind), kind)

      {:wait, wait, bucket} ->
        {:blocked, wake(%{state | bucket: bucket}, wait)}
    end
  end

  defp drop(state, kind), do: update_in(state.queues[kind], &:queue.drop/1)

  # A slot frees with a release, which dispatches. Tokens need a timer.
  defp wake(state, :slot), do: state

  defp wake(state, ms) do
    _ = if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :tick, ms)}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
