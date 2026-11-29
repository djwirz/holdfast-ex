import Config

config :holdfast_ex, ecto_repos: [HoldfastEx.Repo]

# Elixir's own JSON, so there is no JSON library to depend on.
config :postgrex, :json_library, JSON

config :holdfast_ex, HoldfastEx.Repo,
  url: "ecto://postgres:postgres@localhost:5434/holdfast_ex_dev",
  pool_size: 10,
  # Query logs would carry user ids and idempotency keys.
  log: false

config :holdfast_ex,
  # How long a bid's caller is held before it gets `pending` (spec §4).
  bid_deadline_ms: 2_000,
  # How many nodes share the provider's limit (NODE_COUNT, or CLUSTER_NODES).
  node_count: 1,
  # How often an auction's server republishes its public view to every node.
  snapshot_republish_ms: 2_000,
  # Overridden by FAKE_PAYMENTS_URL or STRIPE_SECRET_KEY (runtime.exs).
  payments: HoldfastEx.Payments.Memory,
  # The account's numbers, which `node_count` nodes share (ADR 0008). Stripe's
  # sandbox allows about 25 requests a second and the margin is 5. At most burst +
  # rate go in any second. Part is kept for cancels, captures and lists.
  stripe_gate: [
    rate: 20,
    burst: 5,
    max_in_flight: 8,
    reserve_tokens: 2,
    reserve_in_flight: 2,
    recovery_ms: 10_000
  ],
  # How often the sweep looks for unfinished auctions without a server (ADR 0014).
  sweep_interval_ms: 5_000,
  # How often HoldKeeper compares the provider's holds with the log, and how soon
  # after something changes (ADRs 0006, 0017).
  hold_keeper: [interval_ms: 5_000, nudge_ms: 500],
  # How long a finished auction's server waits before it stops.
  idle_timeout_ms: 60_000,
  http_port: 3000,
  # The one origin that may change anything, compared with the Origin header (spec §9).
  app_origin: "http://localhost:3000",
  secure_cookies: true,
  # Refused in production (spec §9, Q-D1).
  dev_sign_in: config_env() != :prod,
  # A production node checks its settings before it starts (HoldfastEx.Production).
  production: config_env() == :prod,
  # Which address to listen on. Production listens on all (runtime.exs).
  http_ip: :loopback,
  # The header the host's proxy puts the caller's address in, if there is one.
  client_ip_header: nil,
  # Keeps a demo auction open, when an interval is set (runtime.exs).
  demo_keeper: [interval_ms: nil, seconds: 3_600, spare_seconds: 600],
  # A placeholder. Production must set its own (runtime.exs).
  alias_key: "local-development-only-not-a-secret",
  # {requests, per milliseconds}: bids per user, sign-ins per address.
  bid_rate_limit: {10, 10_000},
  auth_rate_limit: {20, 60_000},
  # Holdfast's page, as scripts/fetch-page.sh builds it. Served if it's there.
  web_dist: Path.expand("../vendor/holdfast/web/dist", __DIR__),
  sse_heartbeat_ms: 15_000,
  sse_poll_ms: 10_000,
  # How often the pending bids are counted from the log, for the metrics.
  metrics_sample_ms: 15_000

# Nothing is exported unless OTEL_EXPORTER_OTLP_ENDPOINT says where (runtime.exs).
config :opentelemetry, traces_exporter: :none
config :opentelemetry_experimental, readers: []

# Ids that say what a line is about (spec §8).
config :logger, :default_formatter,
  metadata: [:request_id, :auction_id, :bid_id, :seq, :payment_intent_id]

if config_env() == :prod do
  config :logger, :default_handler, formatter: {HoldfastEx.LogFormatter, %{}}
end

if config_env() == :test, do: import_config("test.exs")
