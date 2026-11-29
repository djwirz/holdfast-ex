defmodule HoldfastEx.AuctionServer do
  @moduledoc """
  The one process that decides an auction's bids (ADRs 0002, 0007, 0014).

  It is a thin shell around the core (ADR 0004): every message becomes a command
  for `HoldfastEx.Auction.decide/3`, the events are appended, and only then is
  the state changed and anyone answered. So memory and replies never run ahead of
  the log (invariant 6). Losing a seq to another writer stops the process, and
  its supervisor starts a fresh one from the log.

  The name is global (ADR 0019): at most one server among connected nodes, most
  of the time. A server that finds the name taken, or loses it when a split heals,
  stops normally. The sequence constraint, not the name, is what keeps two writers
  from both deciding (ADR 0005).

  Each step emits `[:holdfast_ex, :auction, step]` telemetry, with `auction_id`
  and sometimes `bid_id`.

  A bid's trace (`HoldfastEx.Trace`) comes in with the call, is kept beside its
  authorization Task, and leaves with what is published.

  ## Options
    * `:auction_id` (required)
    * `:name` - `nil` for no global name, as a writer nobody can find
    * `:now` - the node's clock, `(-> DateTime.t())`
    * `:alias` - a bidder's public name, `(auction_id, user_id -> String.t())`
    * `:payments` - a `HoldfastEx.Payments` module, by default the configured one
    * `:retry_ms` - the first wait before asking the provider again
    * `:idle_timeout_ms` - how long a finished auction's server stays
  """

  use GenServer, restart: :transient

  alias HoldfastEx.Auction
  alias HoldfastEx.Auctions
  alias HoldfastEx.Event
  alias HoldfastEx.EventStore
  alias HoldfastEx.HoldKeeper
  alias HoldfastEx.Metrics
  alias HoldfastEx.PublicView
  alias HoldfastEx.Snapshots
  alias HoldfastEx.Trace
  alias HoldfastEx.Web.SSE

  @max_retry_ms 5_000
  # Long waits are taken in pieces, so a clock that jumps is noticed.
  @max_close_wait_ms 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    state = %{
      id: Keyword.fetch!(opts, :auction_id),
      core: Auction.new(),
      view: PublicView.new(Keyword.fetch!(opts, :auction_id)),
      now: Keyword.get(opts, :now, &DateTime.utc_now/0),
      alias: Keyword.get(opts, :alias, &HoldfastEx.Alias.of/2),
      payments: Keyword.get_lazy(opts, :payments, &HoldfastEx.Payments.adapter/0),
      retry_ms: Keyword.get(opts, :retry_ms, 100),
      idle_timeout_ms:
        Keyword.get(opts, :idle_timeout_ms, Application.get_env(:holdfast_ex, :idle_timeout_ms)),
      # bid_id => callers waiting for it, each with its deadline timer
      waiters: %{},
      # Task ref => {bid_id, attempt, trace context} for authorizations in flight
      tasks: %{}
    }

    state = Map.put(state, :republish, nil)

    # Replay after init returns, so whoever started us isn't held up by it. It
    # still runs before any message in the mailbox.
    if Keyword.get(opts, :name, :global) == nil or claim(state.id),
      do: {:ok, state, {:continue, :replay}},
      else: {:ok, state, {:continue, :yield}}
  end

  # Takes the auction's name on every connected node, before anyone can call it.
  # The resolver tells the loser of a healed split instead of killing it.
  defp claim(auction_id) do
    name = Auctions.global_name(auction_id)
    resolve = &:global.random_notify_name/3

    case :global.register_name(name, self(), resolve) do
      :yes -> true
      :no -> take_over(name, resolve, :global.whereis_name(name))
    end
  end

  # After a crash the name may still point at our dead predecessor for a moment.
  defp take_over(name, resolve, holder) do
    free? = holder == :undefined or (node(holder) == node() and not Process.alive?(holder))
    free? and :global.re_register_name(name, self(), resolve) == :yes
  end

  # Someone else has the name: its server is the one to talk to.
  @impl true
  def handle_continue(:yield, state), do: {:stop, :normal, state}

  def handle_continue(:replay, state) do
    started = System.monotonic_time()
    events = EventStore.load(state.id)
    core = Auction.replay(events)

    if core.auction == nil do
      {:stop, :normal, state}
    else
      {view, _already_published} = PublicView.fold(state.view, events)
      replayed_in(started)
      state = republish_soon(%{state | core: core, view: view})
      :ok = Snapshots.publish(view)
      schedule_close(state)
      step(state, :replayed)
      resume(state)
    end
  end

  defp replayed_in(started) do
    elapsed = System.monotonic_time() - started
    ms = System.convert_time_unit(elapsed, :native, :microsecond) / 1_000
    :telemetry.execute([:holdfast_ex, :auction, :replay], %{duration_ms: ms}, %{})
  end

  # Bids with no outcome in the log: the work a restart interrupted (spec §7).
  defp resume(state) do
    state.core.bids
    |> Enum.filter(fn {_id, bid} -> bid.status in [:pending, :authorized] end)
    |> Enum.reduce_while({:ok, state}, fn {bid_id, bid}, {:ok, state} ->
      case authorize(state, bid_id, bid, 1) do
        {:ok, state} -> {:cont, {:ok, state}}
        {:conflict, state} -> {:halt, {:conflict, state}}
      end
    end)
    |> noreply()
  end

  # The caller's trace goes on in this process, for as long as we handle its call.
  @impl true
  def handle_call({:traced, context, message}, from, state) do
    Trace.with_context(context, fn ->
      Trace.child("auction.place_bid", %{"auction.id": state.id}, fn ->
        handle_call(message, from, state)
      end)
    end)
  end

  # For a node that has no copy of the snapshot (ADR 0014). It runs after the
  # replay, which is ahead of it in the queue.
  def handle_call(:view, _from, state), do: reply(state, state.view)

  # What happened to a hold at the provider. Only this process appends it
  # (invariant 6).
  def handle_call({:record, command}, _from, state) do
    with {:ok, events} <- Auction.decide(state.core, command, state.now.()),
         {:ok, state} <- commit(state, events) do
      reply(state, :ok)
    else
      {:error, :conflict} -> {:stop, :conflict, state}
      {:error, reason} -> reply(state, {:error, reason})
    end
  end

  def handle_call({:place_bid, params, deadline_ms}, from, state) do
    step(state, :bid_received, params.bid_id)

    case Auction.decide(state.core, {:place_bid, params}, state.now.()) do
      {:ok, events} -> record_bid(state, events, params, from, deadline_ms)
      {:error, {:duplicate, bid_id}} -> await(state, bid_id, from, deadline_ms)
      {:error, reason} -> reply(state, {:error, reason})
    end
  end

  defp record_bid(state, events, %{bid_id: bid_id} = params, from, deadline_ms) do
    case commit(state, events) do
      {:ok, state} ->
        step(state, :bid_placed, bid_id)

        case state.core.bids[bid_id] do
          %{status: :pending} = bid ->
            # A pending bid has no hold yet, so this only starts the Task.
            {:ok, state} = authorize(state, bid_id, bid, 1)
            await(state, bid_id, from, deadline_ms)

          _refused ->
            await(state, bid_id, from, deadline_ms)
        end

      {:error, {:key_used, original}} ->
        used_key(state, original, params)

      {:error, :conflict} ->
        {:stop, :conflict, state}
    end
  end

  # The database knows a key the core didn't. For another auction or amount that
  # is the caller's mistake. For a bid of this auction it means our state is
  # behind the log: another writer.
  defp used_key(state, original, params) do
    cond do
      original.auction_id != state.id or original.amount != params.amount ->
        reply(state, {:error, :key_reused})

      Map.has_key?(state.core.bids, original.bid_id) ->
        reply(state, {:ok, Auctions.bid_view(state.id, state.core, original.bid_id)})

      true ->
        {:stop, :conflict, state}
    end
  end

  @impl true
  def handle_info({ref, result}, state) when is_map_key(state.tasks, ref) do
    Process.demonitor(ref, [:flush])
    {{bid_id, attempt, context}, tasks} = Map.pop!(state.tasks, ref)
    state = %{state | tasks: tasks}
    Trace.with_context(context, fn -> authorized(state, bid_id, attempt, result) end)
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state)
      when is_map_key(state.tasks, ref) do
    {{bid_id, attempt, context}, tasks} = Map.pop!(state.tasks, ref)
    Trace.with_context(context, fn -> retry_later(%{state | tasks: tasks}, bid_id, attempt) end)
  end

  def handle_info({:retry, bid_id, attempt, context}, state) do
    case state.core.bids[bid_id] do
      %{status: status} = bid when status in [:pending, :authorized] ->
        Trace.with_context(context, fn -> noreply(authorize(state, bid_id, bid, attempt)) end)

      _resolved ->
        noreply({:ok, state})
    end
  end

  # The caller has waited long enough: it gets the bid as it stands (`pending`).
  def handle_info({:deadline, bid_id, from}, state) do
    {due, rest} =
      state.waiters |> Map.get(bid_id, []) |> Enum.split_with(fn {f, _timer} -> f == from end)

    for {from, _timer} <- due do
      GenServer.reply(from, {:ok, Auctions.bid_view(state.id, state.core, bid_id)})
    end

    waiters =
      if rest == [],
        do: Map.delete(state.waiters, bid_id),
        else: Map.put(state.waiters, bid_id, rest)

    noreply({:ok, %{state | waiters: waiters}})
  end

  def handle_info(:close, state) do
    step(state, :close_due)

    case Auction.decide(state.core, :close, state.now.()) do
      {:ok, events} ->
        case commit(state, events) do
          {:ok, state} ->
            step(state, :closed)
            noreply({:ok, state})

          # Our clock is ahead of the database's, which is the one that counts
          # (ADR 0018). Wait out what is left by its time.
          {:error, {:before_end, database_now}} ->
            schedule_close(state, database_now)
            noreply({:ok, state})

          {:error, :conflict} ->
            {:stop, :conflict, state}
        end

      {:error, :not_due} ->
        schedule_close(state)
        noreply({:ok, state})
    end
  end

  # A split healed and the other writer kept the name.
  def handle_info({:global_name_conflict, _name}, state), do: {:stop, :normal, state}

  # For a node that lost a message: nothing else would tell it (ADR 0019). A
  # finished auction publishes once more and then stays quiet, so it can idle out.
  def handle_info(:republish, state) do
    :ok = Snapshots.publish(state.view)
    state = %{state | republish: nil}
    state = if finished?(state.core), do: state, else: republish_soon(state)
    noreply({:ok, state})
  end

  # Only a finished auction sets this timeout (see `idle/1`).
  def handle_info(:timeout, state) do
    :ok = Snapshots.publish(state.view)
    {:stop, :normal, state}
  end

  # -- authorization ---------------------------------------------------------

  # What a Task came back with.
  defp authorized(state, bid_id, attempt, {:transient, _reason}),
    do: retry_later(state, bid_id, attempt)

  defp authorized(state, bid_id, _attempt, final) do
    Trace.child("auction.decide_outcome", %{"bid.id": bid_id}, fn ->
      noreply(resolve(state, bid_id, final))
    end)
  end

  # The log already has the hold: decide on it, without asking the provider.
  defp authorize(state, bid_id, %{status: :authorized} = bid, _attempt),
    do: resolve(state, bid_id, {:ok, bid.payment_intent_id, bid.amount_capturable})

  # Under a Task.Supervisor and not linked: we never block on the provider, and a
  # crash there reaches us as a message, not as our own death.
  defp authorize(state, bid_id, bid, attempt) do
    request = %{
      auction_id: state.id,
      bid_id: bid_id,
      user_id: bid.user_id,
      amount: bid.amount,
      placed_at: bid.placed_at
    }

    context = Trace.context()

    task =
      Task.Supervisor.async_nolink(HoldfastEx.TaskSupervisor, __MODULE__, :run_authorization, [
        state.payments,
        request,
        context,
        attempt
      ])

    step(state, :authorize_started, bid_id)
    {:ok, put_in(state.tasks[task.ref], {bid_id, attempt, context})}
  end

  # In the Task.
  @doc false
  def run_authorization(payments, request, context, attempt) do
    Trace.with_context(context, fn ->
      attributes = %{"bid.id": request.bid_id, "auction.id": request.auction_id, attempt: attempt}
      Trace.child("payments.authorize", attributes, fn -> timed_authorize(payments, request) end)
    end)
  end

  defp timed_authorize(payments, request) do
    started = System.monotonic_time(:millisecond)
    result = payments.authorize(request)
    ms = System.monotonic_time(:millisecond) - started
    answer = authorization_kind(result)
    Trace.set(%{result: answer})

    _ =
      with {:ok, intent, _amount} <- result, do: Trace.set(%{"payment_intent.id": intent})

    :telemetry.execute([:holdfast_ex, :authorize, :stop], %{duration_ms: ms}, %{result: answer})
    result
  end

  defp authorization_kind({:ok, _intent, _amount}), do: "held"
  defp authorization_kind({:error, _reason}), do: "refused"
  defp authorization_kind({:transient, _reason}), do: "transient"

  defp retry_later(state, bid_id, attempt) do
    wait = min(state.retry_ms * Integer.pow(2, min(attempt - 1, 10)), @max_retry_ms)
    message = {:retry, bid_id, attempt + 1, Trace.context()}
    _ = Process.send_after(self(), message, wait)
    noreply({:ok, state})
  end

  defp resolve(state, bid_id, result) do
    step(state, :authorization_received, bid_id)
    decide_outcome(state, bid_id, result, state.now.())
  end

  defp decide_outcome(state, bid_id, result, now) do
    %{user_id: user_id} = Map.fetch!(state.core.bids, bid_id)

    command =
      {:authorization, %{bid_id: bid_id, alias: state.alias.(state.id, user_id), result: result}}

    {:ok, events} = Auction.decide(state.core, command, now)

    case commit(state, events) do
      {:ok, state} ->
        step(state, :outcome_appended, bid_id)
        {:ok, settle(state, bid_id)}

      # Our clock is behind the database's, which is the one that counts
      # (ADR 0007). Decide again at its time: the core then says `ended`.
      {:error, {:past_end, database_now}} ->
        decide_outcome(state, bid_id, result, database_now)

      {:error, :conflict} ->
        {:conflict, state}
    end
  end

  # -- the log ---------------------------------------------------------------

  # The only place state changes: after the append has committed.
  defp commit(state, events) do
    next_seq = state.core.version + 1

    with {:ok, stamped} <- append(state, next_seq, events) do
      :ok = Metrics.appended(state.id, stamped)
      core = Enum.reduce(stamped, state.core, &Auction.apply(&2, &1))
      state = show(%{state | core: core}, stamped)
      if Enum.any?(stamped, &changes_holds?/1), do: HoldKeeper.nudge()
      {:ok, state}
    end
  end

  defp append(state, next_seq, events) do
    attributes = %{"auction.id": state.id, "event.seq": next_seq, "event.count": length(events)}

    Trace.child("auction.append", attributes, fn ->
      EventStore.append(state.id, next_seq, events, guard(state, events))
    end)
  end

  # A hold may have stopped mattering, or the winner may be due its capture.
  defp changes_holds?(%{data: %type{}}),
    do: type in [Event.BidAccepted, Event.BidRejected, Event.BidLost, Event.AuctionClosed]

  # Readers hear of it only now, and callers after them. A lost message is read
  # back from the log (ADR 0013).
  defp show(state, stamped) do
    {view, published} = PublicView.fold(state.view, stamped)
    :ok = Snapshots.publish(view)

    Enum.each(published, &broadcast(state.id, &1))

    republish_soon(%{state | view: view})
  end

  # The trace goes with the message, to each node that writes it to a browser.
  defp broadcast(auction_id, {previous, event}) do
    attributes = %{"auction.id": auction_id, "event.seq": event.version}

    Trace.child("auction.publish", attributes, fn ->
      message = {:holdfast_event, previous, event, Trace.context()}
      :ok = Phoenix.PubSub.broadcast(HoldfastEx.PubSub, SSE.topic(auction_id), message)
    end)
  end

  # One timer at a time.
  defp republish_soon(%{republish: nil} = state) do
    wait = Application.fetch_env!(:holdfast_ex, :snapshot_republish_ms)
    %{state | republish: Process.send_after(self(), :republish, wait)}
  end

  defp republish_soon(state), do: state

  # Only an accept (not at or after `ends_at`) and the close (not before it) are
  # refused by time: everything else must be appendable at any time.
  defp guard(state, events) do
    Enum.flat_map(events, fn
      %{data: %Event.BidAccepted{}} -> [ends_at: state.core.auction.ends_at]
      %{data: %Event.AuctionClosed{}} -> [not_before: state.core.auction.ends_at]
      _any_time -> []
    end)
  end

  # -- callers ---------------------------------------------------------------

  defp await(state, bid_id, from, deadline_ms) do
    if state.core.bids[bid_id].status in [:pending, :authorized] do
      timer = Process.send_after(self(), {:deadline, bid_id, from}, deadline_ms)
      waiter = {from, timer}
      waiters = Map.update(state.waiters, bid_id, [waiter], &[waiter | &1])
      noreply({:ok, %{state | waiters: waiters}})
    else
      reply(state, {:ok, Auctions.bid_view(state.id, state.core, bid_id)})
    end
  end

  # A late reply to a caller that gave up is dropped by the runtime (Q-V2), so
  # there is nothing to check before replying.
  defp settle(state, bid_id) do
    {waiting, waiters} = Map.pop(state.waiters, bid_id, [])

    for {from, timer} <- waiting do
      _ = Process.cancel_timer(timer)
      GenServer.reply(from, {:ok, Auctions.bid_view(state.id, state.core, bid_id)})
    end

    if waiting != [], do: step(state, :replied, bid_id)
    %{state | waiters: waiters}
  end

  # -- helpers ---------------------------------------------------------------

  # `now` is our clock's, or the database's after it refused an early close.
  defp schedule_close(state, now \\ nil)

  defp schedule_close(%{core: %{closed: nil, auction: auction}} = state, now) do
    # Rounded up, so the timer never fires a fraction early.
    wait = div(DateTime.diff(auction.ends_at, now || state.now.(), :microsecond) + 999, 1_000)
    _ = Process.send_after(self(), :close, wait |> max(0) |> min(@max_close_wait_ms))
    :ok
  end

  defp schedule_close(_closed, _now), do: :ok

  defp reply(state, reply), do: {:reply, reply, state, idle(state)}

  defp noreply({:ok, state}), do: {:noreply, state, idle(state)}
  defp noreply({:conflict, state}), do: {:stop, :conflict, state}

  # The timeout is cancelled by any message, so it means "nothing happened for
  # this long". Only a finished auction with nothing pending may stop.
  defp idle(state),
    do: if(finished?(state.core), do: state.idle_timeout_ms, else: :infinity)

  # Nothing left to decide: closed with nobody to charge, or the winner captured.
  defp finished?(core) do
    done? = match?(%{winner_bid_id: nil}, core.closed) or core.capture == :succeeded
    done? and not Enum.any?(core.bids, fn {_id, bid} -> bid.status in [:pending, :authorized] end)
  end

  defp step(state, name, bid_id \\ nil) do
    metadata = %{auction_id: state.id, bid_id: bid_id}
    :telemetry.execute([:holdfast_ex, :auction, name], %{}, metadata)
  end
end
