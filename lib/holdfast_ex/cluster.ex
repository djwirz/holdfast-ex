defmodule HoldfastEx.Cluster do
  @moduledoc """
  Keeps this node connected to a fixed list of others (ADR 0012), trying again on
  an interval, so a node that comes back or a healed split rejoins. Everything
  that spans nodes (`:global` names, PubSub) follows the connection.

  Options: `:nodes`, `:interval_ms`.
  """

  use GenServer

  require Logger

  @interval_ms 1_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    # From now on `{:nodeup, node}` and `{:nodedown, node}` arrive as messages.
    :ok = :net_kernel.monitor_nodes(true)

    state = %{
      nodes: Keyword.fetch!(opts, :nodes) -- [node()],
      interval: Keyword.get(opts, :interval_ms, @interval_ms)
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  @impl true
  def handle_info(:connect, state), do: {:noreply, connect(state)}

  def handle_info({:nodeup, node}, state) do
    Logger.info("node up: #{node}")
    {:noreply, state}
  end

  def handle_info({:nodedown, node}, state) do
    Logger.warning("node down: #{node}")
    {:noreply, state}
  end

  # A node that can't be reached can take a while to say so. Only this process
  # waits for it.
  defp connect(state) do
    for node <- state.nodes -- Node.list(), do: Node.connect(node)
    _ = Process.send_after(self(), :connect, state.interval)
    state
  end
end
