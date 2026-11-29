defmodule HoldfastEx.Test.Peers do
  @moduledoc """
  A second node for the cluster tests, started with OTP's `:peer` on this
  machine. It runs the whole application against the same database, and by default
  asks this node's in-memory provider, as two nodes ask one Stripe. That is
  reached over distribution, so a test that splits the two gives the peer its own
  (`provider: :own`): a split between nodes doesn't cut either off from Stripe.
  Distribution stays on loopback.

  The test node talks to its peer over standard input and output, not over
  distribution, so it still can when the two are split.
  """

  import ExUnit.Assertions

  @loopback "{127,0,0,1}"
  @cookie :holdfast_ex_test_cluster

  defstruct [:control, :node, :base]

  @doc "Makes the test node distributed, once per run."
  def start_distribution do
    if not Node.alive?() do
      System.put_env("ERL_EPMD_ADDRESS", "127.0.0.1")
      {_, 0} = System.cmd("epmd", ["-daemon"])
      Application.put_env(:kernel, :inet_dist_use_interface, {127, 0, 0, 1})
      name = :"primary#{System.os_time(:second)}@127.0.0.1"
      {:ok, _} = Node.start(name, name_domain: :longnames)
      true = Node.set_cookie(@cookie)
    end

    :ok
  end

  @doc "Starts a peer, connected, with a web server. It stops with the test."
  def start(opts \\ []) do
    start_distribution()

    args = [~c"-setcookie", Atom.to_charlist(@cookie)] ++ kernel_args()

    {:ok, control, node} =
      :peer.start(%{
        name: :"peer#{System.unique_integer([:positive])}",
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: args
      })

    ExUnit.Callbacks.on_exit(fn -> stop(control) end)

    peer = %__MODULE__{control: control, node: node}
    :ok = call(peer, :code, :add_paths, [:code.get_path()])
    {:ok, _} = call(peer, :application, :ensure_all_started, [:elixir])
    configure(peer, Keyword.get(opts, :provider, :shared))
    {:ok, _} = call(peer, :application, :ensure_all_started, [:holdfast_ex])
    # Its losing writers crash on purpose. After the start, which sets the level.
    :ok = call(peer, :logger, :set_primary_config, [:level, :none])
    connect(peer)
    %{peer | base: web(peer)}
  end

  defp kernel_args, do: [~c"-kernel", ~c"inet_dist_use_interface", String.to_charlist(@loopback)]

  # The test settings, with room for both nodes' database pools.
  defp configure(peer, provider) do
    env = Application.get_all_env(:holdfast_ex)

    repo = Keyword.put(env[HoldfastEx.Repo], :pool_size, 5)

    memory =
      if provider == :shared,
        do: [memory_server: {HoldfastEx.Payments.Memory, node()}],
        else: []

    env
    |> Keyword.merge(memory)
    |> Keyword.put(HoldfastEx.Repo, repo)
    |> Enum.each(&put_env(peer, :holdfast_ex, &1))

    # Spans as on this node, so a test can collect a peer's too. No metrics there.
    Enum.each(Application.get_all_env(:opentelemetry), &put_env(peer, :opentelemetry, &1))
  end

  defp put_env(peer, app, {key, value}),
    do: :ok = call(peer, Application, :put_env, [app, key, value, [persistent: true]])

  # Its own web server, started where it outlives the call that asks for it.
  defp web(peer) do
    spec = call(peer, HoldfastEx.Web, :child_spec, [[port: 0, startup_log: false]])
    {:ok, server} = call(peer, Supervisor, :start_child, [HoldfastEx.Supervisor, spec])
    {:ok, {_ip, port}} = call(peer, ThousandIsland, :listener_info, [server])
    "http://127.0.0.1:#{port}"
  end

  @doc "The auction's servers on this node, found by name or not."
  def local_servers(auction_id) do
    for {_, supervisor, _, _} <- DynamicSupervisor.which_children(HoldfastEx.AuctionSupervisors),
        {_, server, _, _} <- Supervisor.which_children(supervisor),
        is_pid(server),
        :sys.get_state(server).id == auction_id,
        do: server
  end

  @doc "The peer's spans come to this process too."
  def collect_spans(%__MODULE__{} = peer),
    do: :ok = call(peer, :otel_simple_processor, :set_exporter, [:otel_exporter_pid, self()])

  def call(%__MODULE__{control: control}, module, function, args),
    do: :peer.call(control, module, function, args, 30_000)

  @doc "Connects the two nodes and waits until each knows the other's names."
  def connect(%__MODULE__{node: node} = peer) do
    true = Node.set_cookie(node, @cookie)
    true = call(peer, :erlang, :set_cookie, [node(), @cookie])
    assert Node.connect(node)
    :ok = :global.sync()
    :ok = call(peer, :global, :sync, [])
  end

  @doc "Cuts the two apart, as a netsplit: neither can reconnect until `connect/1`."
  def split(%__MODULE__{node: node} = peer) do
    true = Node.set_cookie(node, :wrong)
    true = call(peer, :erlang, :set_cookie, [node(), :also_wrong])
    _ = Node.disconnect(node)
    wait(fn -> node not in Node.list() and node() not in call(peer, :erlang, :nodes, []) end)
  end

  @doc "The node dies at once, as if its machine did."
  def kill(%__MODULE__{node: node} = peer) do
    :ok = call(peer, :timer, :apply_after, [10, :erlang, :halt, [1, [flush: false]]]) |> ok()
    wait(fn -> node not in Node.list() end)
  end

  defp ok({:ok, _timer}), do: :ok

  defp stop(control) do
    :peer.stop(control)
  catch
    :exit, _already_gone -> :ok
  end

  defp wait(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("it never happened")
      true -> Process.sleep(10) && wait(fun, tries - 1)
    end
  end
end
