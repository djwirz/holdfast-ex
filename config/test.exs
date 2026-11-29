import Config

config :holdfast_ex, HoldfastEx.Repo,
  url: "ecto://postgres:postgres@localhost:5434/holdfast_ex_test"

# Tests start sweeps and set timings themselves, and their own server on a free port.
config :holdfast_ex,
  sweep_interval_ms: nil,
  http_port: nil,
  # So a lost copy heals within a test's patience.
  snapshot_republish_ms: 50,
  # Tests run passes themselves.
  hold_keeper: [interval_ms: nil, nudge_ms: nil],
  # Fast enough that stubbed calls never wait, even after a stubbed 429.
  stripe_gate: [
    rate: 1_000,
    burst: 100,
    max_in_flight: 50,
    reserve_tokens: 2,
    reserve_in_flight: 2,
    recovery_ms: 100
  ],
  stripe_secret_key: "sk_test_stubbed",
  web_dist: nil

config :logger, level: :warning

# Spans are handed over as they end, to whichever test asks for them.
config :opentelemetry, span_processor: :simple

# Metrics are collected when a test says so.
config :opentelemetry_experimental,
  readers: [
    %{
      module: :otel_metric_reader,
      config: %{exporter: {:otel_metric_exporter_pid, {:otel_metric, :metrics_probe}}}
    }
  ]

config :holdfast_ex, metrics_sample_ms: nil
