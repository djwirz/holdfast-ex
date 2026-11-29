import Config

# Not read by tests: they set everything themselves, and an inherited variable must
# not change what they run against.
if config_env() != :test do
  if port = System.get_env("PORT") do
    config :holdfast_ex,
      http_port: String.to_integer(port),
      app_origin: "http://localhost:#{port}"
  end

  if origin = System.get_env("APP_ORIGIN"), do: config(:holdfast_ex, app_origin: origin)
  if dir = System.get_env("WEB_DIST"), do: config(:holdfast_ex, web_dist: dir)

  if max = System.get_env("BID_RATE_LIMIT") do
    config :holdfast_ex, bid_rate_limit: {String.to_integer(max), 10_000}
  end

  if max = System.get_env("AUTH_RATE_LIMIT") do
    config :holdfast_ex, auth_rate_limit: {String.to_integer(max), 60_000}
  end

  # Blank counts as unset, as in .env.example.
  env = fn name ->
    case System.get_env(name) do
      value when value in [nil, ""] -> nil
      value -> value
    end
  end

  case {env.("FAKE_PAYMENTS_URL"), env.("STRIPE_SECRET_KEY")} do
    {nil, nil} ->
      :ok

    {url, nil} ->
      config :holdfast_ex, payments: HoldfastEx.Payments.HttpFake, fake_payments_url: url

    {nil, key} ->
      config :holdfast_ex,
        payments: HoldfastEx.Payments.Stripe,
        stripe_secret_key: key,
        stripe_publishable_key: env.("STRIPE_PUBLISHABLE_KEY"),
        stripe_webhook_secret: env.("STRIPE_WEBHOOK_SECRET")

    _both ->
      raise "set FAKE_PAYMENTS_URL or STRIPE_SECRET_KEY, not both"
  end

  # The other nodes to stay connected to (ADR 0012), this one included or not.
  cluster =
    (env.("CLUSTER_NODES") || "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.to_atom(String.trim(&1)))

  if cluster != [], do: config(:holdfast_ex, cluster_nodes: cluster)

  # How many nodes share the account's limit. By default, the cluster's size.
  nodes =
    case env.("NODE_COUNT") do
      nil -> max(length(cluster), 1)
      count -> String.to_integer(count)
    end

  config :holdfast_ex, node_count: nodes

  # The gate, as the account's numbers: each node takes its share at start. A run
  # against the fake raises these and writes down what it used.
  gate =
    Enum.flat_map(
      [
        rate: "STRIPE_ACCOUNT_RATE",
        burst: "STRIPE_BURST",
        max_in_flight: "STRIPE_MAX_IN_FLIGHT",
        reserve_tokens: "STRIPE_RESERVE_TOKENS",
        reserve_in_flight: "STRIPE_RESERVE_IN_FLIGHT"
      ],
      fn {option, name} ->
        value = env.(name)
        if value, do: [{option, String.to_integer(value)}], else: []
      end
    )

  # Keyword config merges, so what isn't set keeps config.exs's value.
  if gate != [], do: config(:holdfast_ex, stripe_gate: gate)

  # Traces and metrics go out over OTLP. The exporter reads the endpoint and its
  # headers (which carry the token) from the standard OTEL_EXPORTER_OTLP_*
  # variables, so no secret is written into config.
  if env.("OTEL_EXPORTER_OTLP_ENDPOINT") do
    config :opentelemetry,
      traces_exporter: :otlp,
      resource: [
        service: [name: "holdfast-ex", instance: [id: Atom.to_string(node())]],
        deployment: [environment: env.("DEPLOYMENT_ENVIRONMENT") || "local"]
      ]

    metrics = %{export_interval_ms: 15_000, exporter: {:otel_exporter_metrics_otlp, %{}}}

    config :opentelemetry_experimental,
      readers: [%{module: :otel_metric_reader, config: metrics}]
  end

  if config_env() == :prod do
    config :holdfast_ex,
      alias_key: System.fetch_env!("ALIAS_KEY"),
      app_origin: System.fetch_env!("APP_ORIGIN")
  end
end
