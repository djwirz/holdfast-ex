defmodule HoldfastEx.TelemetryTest do
  @moduledoc """
  Spec §8: one bid's spans hang together across the processes it passes through,
  the numbers the alerts watch move, and log lines carry ids and nothing else.
  """

  use HoldfastEx.Test.DBCase, async: false

  require Record

  import HoldfastEx.Test.HTTP

  alias HoldfastEx.HoldKeeper
  alias HoldfastEx.LogFormatter
  alias HoldfastEx.Metrics
  alias HoldfastEx.StripeGate
  alias HoldfastEx.Test.Spans
  alias HoldfastEx.Trace

  @moduletag :capture_log

  Record.defrecordp(
    :metric,
    Record.extract(:metric, from_lib: "opentelemetry_experimental/include/otel_metrics.hrl")
  )

  describe "a bid's trace" do
    setup do
      Spans.collect()
      %{base: start_server()}
    end

    test "runs from the request to the browser written to", %{base: base} do
      auction = open_auction()
      cookie = sign_in(base, "ann")
      stream = open_stream(base, auction)
      assert {%{event: "snapshot"}, stream} = next_event(stream)
      _ = Spans.drain(100)

      assert bid(base, auction, cookie, 500, "k1").status == 201
      assert {%{event: "bid.accepted"}, _} = next_event(stream)

      spans = Spans.drain()
      assert [_one_trace] = spans |> Enum.map(& &1.trace) |> Enum.uniq()

      root = "POST /api/auctions/:id/bids"
      placed = ["auction.place_bid", "auction.call", root]

      assert Spans.path(spans, Spans.one(spans, "payments.authorize")) ==
               ["payments.authorize" | placed]

      assert Spans.path(spans, Spans.one(spans, "sse.write")) ==
               ["sse.write", "auction.publish", "auction.decide_outcome" | placed]

      # One append for the bid placed, one for what was decided.
      assert 2 == Enum.count(spans, &(&1.name == "auction.append"))
      assert %{"http.response.status_code": 201} = Spans.one(spans, root).attributes
    end

    test "carries ids, never who bid or the key", %{base: base} do
      auction = open_auction()
      cookie = sign_in(base, "ann")
      _ = Spans.drain(100)
      bid(base, auction, cookie, 500, "a-secret-looking-key")

      values =
        Spans.drain() |> Enum.flat_map(&Map.values(&1.attributes)) |> Enum.map(&to_string/1)

      assert auction in values

      %{rows: [[user]]} = HoldfastEx.Repo.query!("SELECT user_id FROM bid_keys")
      refute Enum.any?(values, &(&1 =~ user or &1 =~ "a-secret-looking-key" or &1 =~ "ann"))
    end

    test "nothing else starts one" do
      auction = open_auction()
      _ = server(auction)
      {:ok, _} = Auctions.place_bid(auction, offer("ann", 500))
      HoldKeeper.run()
      StripeGate.run(:list, fn -> :ok end)

      assert Spans.drain() == []
    end

    test "has the wait for the gate and the provider's call" do
      Trace.root("test", %{}, fn -> StripeGate.run(:authorize, fn -> :ok end) end)

      spans = Spans.drain()
      assert Spans.path(spans, Spans.one(spans, "gate.wait")) == ["gate.wait", "test"]

      assert Spans.path(spans, Spans.one(spans, "provider.request")) == [
               "provider.request",
               "test"
             ]
    end
  end

  describe "metrics" do
    # The SDK sends every instrument's data to whoever has this name.
    defp collect do
      Process.register(self(), :metrics_probe)
      :ok = :otel_meter_server.force_flush()
      Process.unregister(:metrics_probe)
      Map.new(received())
    end

    defp received do
      receive do
        {:otel_metric, metric(name: name, data: data)} ->
          [{name, elem(data, 1)} | received()]
      after
        0 -> []
      end
    end

    test "counts bid outcomes by reason, from what was appended" do
      auction = open_auction()
      {:ok, _} = Auctions.place_bid(auction, offer("ann", 500))
      {:ok, _} = Auctions.place_bid(auction, offer("bob", 500))

      points = collect() |> Map.fetch!(:holdfast_bids) |> inspect()
      assert points =~ "accepted"
      assert points =~ "below_minimum"
    end

    test "every gauge reads" do
      for name <- Map.keys(collect()), do: assert(is_atom(name))

      for gauge <- [
            :holdfast_holds_unwanted,
            :holdfast_holds_unwanted_oldest_seconds,
            :holdfast_holds_list_age_seconds,
            :holdfast_capture_failures,
            :holdfast_gate_safety_wait_seconds,
            :holdfast_bids_pending,
            :holdfast_bids_pending_oldest_seconds,
            :holdfast_vm_memory_bytes
          ] do
        assert [{value, _attributes} | _] = Metrics.observe(gauge)
        assert is_number(value)
      end
    end

    test "an unwanted hold ages until the provider no longer lists it" do
      auction = open_auction()
      {:ok, _} = Auctions.place_bid(auction, offer("ann", 500))
      {:ok, _} = Auctions.place_bid(auction, offer("bob", 600))
      Memory.script_effects(fn :cancel, _ -> {:error, "rate_limited"} end)

      HoldKeeper.run()
      assert [{1, _}] = Metrics.observe(:holdfast_holds_unwanted)
      Process.sleep(20)
      HoldKeeper.run()
      assert [{seconds, _}] = Metrics.observe(:holdfast_holds_unwanted_oldest_seconds)
      assert seconds >= 0.02

      Memory.script_effects(fn _, _ -> :ok end)
      # Past the backoff of the failed cancel: a pass with none, then the list.
      HoldKeeper.run()
      HoldKeeper.run()
      assert [{0, _}] = Metrics.observe(:holdfast_holds_unwanted)
    end

    test "captures that keep failing are counted" do
      auction = open_auction(300)
      {:ok, _} = Auctions.place_bid(auction, offer("ann", 500))
      Memory.script_effects(fn _, _ -> {:error, "refused"} end)
      eventually(fn -> count(auction, Event.AuctionClosed) == 1 end)

      past = System.monotonic_time(:millisecond) - 1
      backoff = HoldKeeper.run()
      HoldKeeper.run(Memory, Map.new(backoff, fn {k, {n, _}} -> {k, {n, past}} end))

      assert [{2, _}] = Metrics.observe(:holdfast_capture_failures)
    end

    test "a safety call stuck at the gate shows how long" do
      slots = Application.fetch_env!(:holdfast_ex, :stripe_gate)[:max_in_flight]
      test = self()

      holders =
        for _ <- 1..slots do
          spawn(fn ->
            StripeGate.run(:list, fn ->
              send(test, :holding)
              Process.sleep(:infinity)
            end)
          end)
        end

      for _ <- 1..slots, do: assert_receive(:holding, 2_000)
      queued = spawn(fn -> StripeGate.run(:cancel, fn -> :ok end) end)
      Process.sleep(30)

      waits = Map.new(StripeGate.waiting())
      assert waits.cancel >= 30
      assert waits.capture == 0

      Enum.each([queued | holders], &Process.exit(&1, :kill))
    end

    test "pending bids are counted from the log" do
      auction = open_auction()
      Memory.pause()
      task = Task.async(fn -> Auctions.place_bid(auction, offer("ann", 500)) end)
      eventually(fn -> Memory.waiting() != [] end)

      Metrics.sample()
      assert [{1, _}] = Metrics.observe(:holdfast_bids_pending)

      Memory.release()
      Task.await(task)
      Metrics.sample()
      assert [{0, _}] = Metrics.observe(:holdfast_bids_pending)
    end
  end

  describe "the exporter's config" do
    # Grafana Cloud takes only cumulative counters and histograms and answers 400
    # to delta, which this SDK uses for them unless the reader says otherwise.
    test "asks for cumulative temporality for every instrument kind" do
      previous = System.get_env("OTEL_EXPORTER_OTLP_ENDPOINT")
      System.put_env("OTEL_EXPORTER_OTLP_ENDPOINT", "http://localhost:4318")

      on_exit(fn ->
        if previous,
          do: System.put_env("OTEL_EXPORTER_OTLP_ENDPOINT", previous),
          else: System.delete_env("OTEL_EXPORTER_OTLP_ENDPOINT")
      end)

      config = Config.Reader.read!("config/runtime.exs", env: :dev, target: :host)

      [%{module: :otel_metric_reader, config: reader}] =
        config[:opentelemetry_experimental][:readers]

      kinds = [
        :counter,
        :observable_counter,
        :updown_counter,
        :observable_updowncounter,
        :histogram,
        :observable_gauge
      ]

      for kind <- kinds do
        assert reader.default_temporality_mapping[kind] == :temporality_cumulative
      end
    end
  end

  describe "a log line" do
    defp line(event) do
      event
      |> LogFormatter.format(%{})
      |> IO.iodata_to_binary()
      |> JSON.decode!()
    end

    test "is one JSON object with the ids, and no other metadata" do
      meta = %{time: 0, auction_id: "a", seq: 3, user_id: "u", pid: self()}
      fields = line(%{level: :info, msg: {:string, "appended bid_accepted"}, meta: meta})

      assert fields == %{
               "level" => "info",
               "message" => "appended bid_accepted",
               "auction_id" => "a",
               "seq" => 3,
               "time" => "1970-01-01T00:00:00.000000Z"
             }
    end

    test "takes reports, formats and bytes that aren't text" do
      assert line(%{level: :error, msg: {:report, %{a: 1}}, meta: %{}})["message"] =~ "a"
      assert line(%{level: :error, msg: {"~p", [:x]}, meta: %{}})["message"] == "x"
      assert line(%{level: :error, msg: {:string, <<255>>}, meta: %{}})["message"] != nil

      long = String.duplicate("é", 10_000)
      assert line(%{level: :error, msg: {:string, long}, meta: %{}})["message"] =~ "(cut)"
    end

    test "never raises, so the handler is never dropped" do
      fields = line(%{level: :error, msg: {"~p ~p", [:one]}, meta: %{}})
      assert fields["message"] == "unformattable log event"
    end
  end
end
