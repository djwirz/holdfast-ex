defmodule HoldfastEx.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    :ok = HoldfastEx.Payments.check_config!()

    children =
      [
        HoldfastEx.Repo,
        {Phoenix.PubSub, name: HoldfastEx.PubSub}
      ] ++
        cluster(Application.get_env(:holdfast_ex, :cluster_nodes, [])) ++
        [
          {Registry, keys: :unique, name: HoldfastEx.Registry},
          # Every call to a payment provider takes its turn here (ADR 0008).
          {HoldfastEx.StripeGate, [name: HoldfastEx.StripeGate] ++ gate()},
          {Task.Supervisor, name: HoldfastEx.TaskSupervisor},
          # Started whatever the adapter: it does nothing unless it is the one.
          HoldfastEx.Payments.Memory,
          HoldfastEx.Snapshots,
          HoldfastEx.RateLimit,
          {DynamicSupervisor, name: HoldfastEx.AuctionSupervisors},
          {HoldfastEx.Sweep,
           name: HoldfastEx.Sweep,
           interval_ms: Application.fetch_env!(:holdfast_ex, :sweep_interval_ms)},
          {HoldfastEx.HoldKeeper,
           [name: HoldfastEx.HoldKeeper] ++ Application.fetch_env!(:holdfast_ex, :hold_keeper)}
        ] ++ web(Application.fetch_env!(:holdfast_ex, :http_port))

    # Each child leans on the ones before it: if one is restarted, so are the
    # ones after it.
    Supervisor.start_link(children, strategy: :rest_for_one, name: HoldfastEx.Supervisor)
  end

  defp cluster([]), do: []
  defp cluster(nodes), do: [{HoldfastEx.Cluster, nodes: nodes}]

  # This node's share of the account's limit.
  defp gate do
    settings = Application.fetch_env!(:holdfast_ex, :stripe_gate)
    HoldfastEx.StripeGate.share(settings, Application.fetch_env!(:holdfast_ex, :node_count))
  end

  # Last, so requests arrive only once everything they need is up.
  defp web(nil), do: []
  defp web(port), do: [{HoldfastEx.Web, port: port}]
end
