defmodule HoldfastEx.HoldKeeper do
  @moduledoc """
  The one loop that makes the provider match the log (ADRs 0006, 0017), on every
  node, at start, on an interval and soon after a nudge.

  A pass captures the winners still due, then lists the live holds and, only then,
  reads each auction's log, and cancels what `HoldfastEx.Holds` calls unwanted. A
  hold whose auction isn't in our log is someone else's and is left alone.
  Results are recorded by the auction's server, the only writer. Running a pass
  again, or on two nodes at once, is safe.

  A pass runs in a task of its own, so a slow provider never blocks a nudge. A
  call that fails waits twice as long each time before the next try.

  Options: `:interval_ms` (`nil` never runs by itself), `:nudge_ms` (how long
  after a nudge, `nil` to ignore them), `:payments`, `:name`.
  """

  use GenServer

  alias HoldfastEx.Auction
  alias HoldfastEx.Auctions
  alias HoldfastEx.EventStore
  alias HoldfastEx.Holds
  alias HoldfastEx.Payments

  require Logger

  @first_backoff_ms 1_000
  @max_backoff_ms 5 * 60 * 1_000
  @max_concurrency 8

  @typedoc "Failing calls: `{operation, intent}` to how often, and when to try again."
  @type backoff :: %{{:cancel | :capture, String.t()} => {pos_integer(), integer()}}

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "Something changed that may have left a hold unwanted, or a winner due."
  @spec nudge(GenServer.server()) :: :ok
  def nudge(keeper \\ __MODULE__), do: GenServer.cast(keeper, :nudge)

  @doc "One pass, now, in the caller. Returns what is still failing."
  @spec run(module(), backoff()) :: backoff()
  def run(payments \\ Payments.adapter(), backoff \\ %{}) do
    {capture_failures, captured} = capture_winners(payments, backoff)
    {cancel_failures, canceled} = cancel_unwanted(payments, backoff)

    most = capture_failures |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.max(fn -> 0 end)

    :telemetry.execute(
      [:holdfast_ex, :hold_keeper, :pass],
      %{captured: captured, canceled: canceled, capture_failures: most},
      %{}
    )

    Map.merge(capture_failures, cancel_failures)
  rescue
    # The database being away must not take the loop with it.
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.error("hold keeper pass failed: #{Exception.message(error)}")
      backoff
  end

  # -- the process -----------------------------------------------------------

  @impl true
  def init(opts) do
    state = %{
      interval: opts[:interval_ms],
      nudge_ms: opts[:nudge_ms],
      payments: Keyword.get_lazy(opts, :payments, &Payments.adapter/0),
      # {timer ref, when it fires}
      timer: nil,
      task: nil,
      nudged?: false,
      backoff: %{}
    }

    if state.interval, do: {:ok, state, {:continue, :pass}}, else: {:ok, state}
  end

  @impl true
  def handle_continue(:pass, state), do: {:noreply, start_pass(state)}

  @impl true
  def handle_cast(:nudge, %{nudge_ms: nil} = state), do: {:noreply, state}

  # A pass already running may have read the log before this change.
  def handle_cast(:nudge, %{task: %Task{}} = state), do: {:noreply, %{state | nudged?: true}}

  def handle_cast(:nudge, state), do: {:noreply, schedule(state, state.nudge_ms)}

  @impl true
  def handle_info(:pass, %{task: nil} = state), do: {:noreply, start_pass(state)}
  def handle_info(:pass, state), do: {:noreply, %{state | nudged?: true}}

  def handle_info({ref, backoff}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finished(%{state | backoff: backoff})}
  end

  # The pass crashed, which it reported. The next one starts from the log again.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{task: %Task{ref: ref}} = state),
    do: {:noreply, finished(state)}

  defp start_pass(state) do
    state = cancel_timer(state)

    task =
      Task.Supervisor.async_nolink(HoldfastEx.TaskSupervisor, __MODULE__, :run, [
        state.payments,
        state.backoff
      ])

    %{state | task: task, nudged?: false}
  end

  # Next: soon if nudged meanwhile, else when a failed call is due or the
  # interval is up.
  defp finished(state) do
    state = %{state | task: nil}

    cond do
      state.nudged? ->
        schedule(%{state | nudged?: false}, state.nudge_ms)

      state.interval ->
        now = now()
        retries = for {_key, {_failures, at}} <- state.backoff, do: max(at - now, 100)
        schedule(state, Enum.min([state.interval | retries]))

      true ->
        state
    end
  end

  # One timer, for whichever reason comes first.
  defp schedule(state, in_ms) do
    at = now() + in_ms

    case state.timer do
      {_ref, due} when due <= at ->
        state

      _later_or_none ->
        state = cancel_timer(state)
        %{state | timer: {Process.send_after(self(), :pass, in_ms), at}}
    end
  end

  defp cancel_timer(%{timer: nil} = state), do: state

  defp cancel_timer(%{timer: {ref, _at}} = state) do
    _ = Process.cancel_timer(ref)
    %{state | timer: nil}
  end

  # -- captures --------------------------------------------------------------

  # Driven by the log, not by the provider's list: a hold captured just before a
  # crash is no longer live, and still has to be recorded.
  defp capture_winners(payments, backoff) do
    Enum.reduce(EventStore.capture_due_ids(), {%{}, 0}, fn auction_id, acc ->
      case auction_id |> state_of() |> Holds.capture_due() do
        nil -> acc
        due -> capture_or_wait(payments, backoff, auction_id, due, acc)
      end
    end)
  end

  defp capture_or_wait(payments, backoff, auction_id, due, {failing, done}) do
    key = {:capture, due.payment_intent_id}

    if waiting?(backoff, key) do
      {Map.put(failing, key, backoff[key]), done}
    else
      case payments.capture(due.payment_intent_id, due.amount) do
        :ok ->
          record(auction_id, {:record_capture, :ok})
          {failing, done + 1}

        {:error, reason} ->
          failed("capture", auction_id, due.payment_intent_id, reason)
          record(auction_id, {:record_capture, {:error, reason}})
          {Map.put(failing, key, again(backoff, key)), done}
      end
    end
  end

  # -- cancels ---------------------------------------------------------------

  defp cancel_unwanted(payments, backoff) do
    case payments.list_holds() do
      {:ok, holds} ->
        # The log is read after the list, never before (ADR 0017).
        unwanted = unwanted(holds)
        # What the alarm for orphaned holds watches (spec §8).
        ids = Enum.map(unwanted, & &1.id)
        :telemetry.execute([:holdfast_ex, :hold_keeper, :listed], %{}, %{unwanted: ids})
        cancel_all(unwanted, payments, backoff)

      {:error, reason} ->
        Logger.warning("hold keeper couldn't list holds: #{reason}")
        {Map.filter(backoff, &match?({{:cancel, _}, _}, &1)), 0}
    end
  end

  defp unwanted(holds) do
    holds
    |> Enum.group_by(& &1.auction_id)
    |> Enum.flat_map(fn {auction_id, holds} ->
      case state_of(auction_id) do
        # Not in our log: another database or app on the same account.
        %{auction: nil} -> []
        state -> Holds.unwanted(state, holds)
      end
    end)
  end

  defp state_of(auction_id) do
    case Ecto.UUID.cast(auction_id) do
      {:ok, ^auction_id} -> auction_id |> EventStore.load() |> Auction.replay()
      _ -> Auction.new()
    end
  end

  defp cancel_all(holds, payments, backoff) do
    {waiting, due} = Enum.split_with(holds, &waiting?(backoff, {:cancel, &1.id}))
    still = Map.new(waiting, &{{:cancel, &1.id}, backoff[{:cancel, &1.id}]})

    HoldfastEx.TaskSupervisor
    |> Task.Supervisor.async_stream_nolink(due, &{&1, payments.cancel(&1.id)},
      max_concurrency: @max_concurrency,
      # Waiting for a turn at the gate takes as long as it takes.
      timeout: :infinity
    )
    |> Enum.reduce({still, 0}, fn
      {:ok, {hold, :ok}}, {failing, done} ->
        record(hold.auction_id, {:record_release, hold.id})
        {failing, done + 1}

      {:ok, {hold, {:error, reason}}}, {failing, done} ->
        failed("cancel", hold.auction_id, hold.id, reason)
        key = {:cancel, hold.id}
        {Map.put(failing, key, again(backoff, key)), done}

      # It crashed, which was reported. The next pass finds the hold again.
      {:exit, _reason}, acc ->
        acc
    end)
  end

  # -- helpers ---------------------------------------------------------------

  # If it can't be recorded, the effect still happened. A capture is asked again
  # next pass and succeeds; a release only loses its line in the log.
  defp record(auction_id, command) do
    case Auctions.record_effect(auction_id, command) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("couldn't record for #{auction_id}: #{inspect(reason)}")
    end
  end

  defp failed(operation, auction_id, intent, reason) do
    Logger.warning("#{operation} of #{intent} (auction #{auction_id}) failed: #{reason}")

    :telemetry.execute(
      [:holdfast_ex, :hold_keeper, :failed],
      %{count: 1},
      %{operation: operation, auction_id: auction_id, payment_intent_id: intent}
    )
  end

  defp waiting?(backoff, key) do
    case backoff[key] do
      {_failures, at} -> now() < at
      nil -> false
    end
  end

  defp again(backoff, key) do
    {failures, _at} = Map.get(backoff, key, {0, 0})
    wait = min(@first_backoff_ms * Integer.pow(2, min(failures, 10)), @max_backoff_ms)
    {failures + 1, now() + wait}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
