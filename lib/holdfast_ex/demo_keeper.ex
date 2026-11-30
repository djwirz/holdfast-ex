defmodule HoldfastEx.DemoKeeper do
  @moduledoc """
  Keeps a demo auction to bid on (acceptance criterion 1): auctions last a day at
  most, so a deployed demo would otherwise soon be empty. It opens one, with the
  seed command's values, whenever none has long enough left to run.

  Off unless an interval is configured. On two nodes at once (a deploy overlap) it
  may open two, which is harmless.

  Options: `:interval_ms` (`nil` never by itself), `:seconds` (how long an auction
  runs), `:spare_seconds` (the next one opens when this much is left).
  """

  use GenServer

  alias HoldfastEx.Auctions
  alias HoldfastEx.EventStore

  require Logger

  @title "Demo: a synthetic lamp"

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  def title, do: @title

  @doc "One check, now, in the caller. Opens an auction if one is wanted."
  @spec run(keyword()) :: :ok
  def run(opts) do
    if not EventStore.open_beyond?(@title, Keyword.fetch!(opts, :spare_seconds)) do
      params = Auctions.synthetic(DateTime.utc_now(), Keyword.fetch!(opts, :seconds), @title)
      {:ok, id} = Auctions.create(params)
      Logger.info("opened a demo auction", auction_id: id)
    end

    :ok
  rescue
    # The database being away must not take the loop with it.
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("demo keeper failed: #{Exception.message(error)}")
  end

  @impl true
  def init(opts) do
    if opts[:interval_ms], do: {:ok, opts, {:continue, :check}}, else: {:ok, opts}
  end

  @impl true
  def handle_continue(:check, opts), do: {:noreply, check(opts)}

  @impl true
  def handle_info(:check, opts), do: {:noreply, check(opts)}

  defp check(opts) do
    :ok = run(opts)
    _ = Process.send_after(self(), :check, opts[:interval_ms])
    opts
  end
end
