defmodule HoldfastEx.Snapshots do
  @moduledoc """
  This node's copy of each auction's public view, in ETS (ADRs 0009, 0019). Reads
  never touch an auction's server. The server publishes its view after each
  append and on an interval, to every node, and each node keeps the newest it has
  seen. The row stays when a finished server stops (ADR 0014).

  A row is only ever replaced by a later version, so an old or late message can't
  undo a newer one.

  The process owns the table (a table dies with its owner) and takes the other
  nodes' views from PubSub.
  """

  use GenServer

  alias HoldfastEx.PublicView

  @topic "snapshots"

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Keeps a view here, and sends it to every node."
  @spec publish(PublicView.t()) :: :ok
  def publish(%PublicView{} = view) do
    :ok = put(view)
    :ok = Phoenix.PubSub.broadcast(HoldfastEx.PubSub, @topic, {__MODULE__, view})
  end

  @doc "Keeps a view on this node, unless it has a later one."
  @spec put(PublicView.t()) :: :ok
  def put(%PublicView{id: id, version: version} = view) do
    row = {id, version, view}

    if not :ets.insert_new(__MODULE__, row), do: replace_older(row)
    :ok
  end

  # Compare and replace in one step: other processes write this table too.
  defp replace_older({id, version, _view} = row) do
    older = [{{id, :"$1", :_}, [{:<, :"$1", version}], [{:const, row}]}]
    _ = :ets.select_replace(__MODULE__, older)
    :ok
  end

  @spec get(String.t()) :: PublicView.t() | nil
  def get(auction_id) do
    case :ets.lookup(__MODULE__, auction_id) do
      [{_, _, view}] -> view
      [] -> nil
    end
  end

  @doc "Forgets a copy, as a node that never had it. For tests."
  def delete(auction_id) do
    true = :ets.delete(__MODULE__, auction_id)
    :ok
  end

  @impl true
  def init(nil) do
    _ = :ets.new(__MODULE__, [:named_table, :public, read_concurrency: true])
    :ok = Phoenix.PubSub.subscribe(HoldfastEx.PubSub, @topic)
    {:ok, nil}
  end

  @impl true
  def handle_info({__MODULE__, view}, state) do
    :ok = put(view)
    {:noreply, state}
  end
end
