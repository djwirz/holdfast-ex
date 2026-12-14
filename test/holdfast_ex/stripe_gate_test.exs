defmodule HoldfastEx.StripeGateTest do
  @moduledoc "The gate's arithmetic, and that a flood of bids never delays a cancel (ADR 0008)."

  use ExUnit.Case, async: true
  use ExUnitProperties

  import HoldfastEx.Test.DBCase, only: [eventually: 1]

  alias HoldfastEx.StripeGate
  alias HoldfastEx.StripeGate.Bucket

  @opts [rate: 10, burst: 5, max_in_flight: 4, reserve_tokens: 2, reserve_in_flight: 1]

  describe "the bucket" do
    property "bids never touch the reserve, and calls never outrun the rate" do
      step =
        one_of([
          tuple({constant(:take), member_of([:bid, :safety])}),
          constant(:release),
          constant(:throttle),
          tuple({constant(:wait), integer(1..2_000)})
        ])

      check all steps <- list_of(step, max_length: 80) do
        Enum.reduce(steps, {Bucket.new(@opts, 0), 0, 0}, fn
          {:take, kind}, {bucket, now, taken} ->
            case Bucket.take(bucket, kind, now) do
              {:ok, next} ->
                assert next.in_flight <= 4
                if kind == :bid, do: assert(next.tokens >= 2 - 1.0e-9 and next.in_flight <= 3)
                assert taken + 1 <= 5 + 10 * now / 1_000 + 1.0e-9
                {next, now, taken + 1}

              {:wait, wait, next} ->
                assert wait == :slot or wait > 0
                {next, now, taken}
            end

          :release, {%{in_flight: 0} = bucket, now, taken} ->
            {bucket, now, taken}

          :release, {bucket, now, taken} ->
            {Bucket.release(bucket), now, taken}

          :throttle, {bucket, now, taken} ->
            {Bucket.throttle(bucket, now), now, taken}

          {:wait, ms}, {bucket, now, taken} ->
            {bucket, now + ms, taken}
        end)
      end
    end

    test "the wait it names is enough" do
      bucket = Bucket.new(@opts, 0)

      bucket =
        Enum.reduce(1..3, bucket, fn _, b ->
          {:ok, b} = Bucket.take(b, :bid, 0)
          Bucket.release(b)
        end)

      assert {:wait, wait, bucket} = Bucket.take(bucket, :bid, 0)
      assert {:ok, _} = Bucket.take(bucket, :bid, wait)
    end

    test "a throttle halves the rate, which recovers, and leaves the reserve" do
      bucket = Bucket.throttle(Bucket.new(@opts, 0), 0)

      assert bucket.rate == 5.0
      assert {:wait, _, _} = Bucket.take(bucket, :bid, 0)
      assert {:ok, _} = Bucket.take(bucket, :safety, 0)

      assert {:ok, later} = Bucket.take(bucket, :bid, 10_000)
      assert later.rate == 10.0
    end

    test "a reserve that leaves nothing for bids is refused" do
      assert_raise ArgumentError, fn -> Bucket.new([{:reserve_tokens, 5} | @opts], 0) end
    end
  end

  describe "a node's share" do
    test "of the defaults: all the nodes together stay within the account's limit" do
      defaults = [rate: 20, burst: 5, max_in_flight: 8, reserve_tokens: 2, reserve_in_flight: 2]
      assert StripeGate.share(defaults, 1) == defaults

      for nodes <- 2..6 do
        share = StripeGate.share(defaults, nodes)
        assert %Bucket{} = Bucket.new(share, 0)
        # At most the burst and one second's refill go in any second.
        assert nodes * (share[:burst] + share[:rate]) <= 25 + 1.0e-9
      end

      two = StripeGate.share(defaults, 2)

      assert Enum.sort(two) ==
               Enum.sort(
                 rate: 10.0,
                 burst: 2,
                 max_in_flight: 4,
                 reserve_tokens: 1,
                 reserve_in_flight: 1
               )
    end
  end

  describe "the process" do
    setup do
      # So slow a refill (a token in 100 seconds) that only the reserve can
      # explain a cancel within the 10 that `assert_receive` waits.
      opts = [rate: 0.01, burst: 4, max_in_flight: 3, reserve_tokens: 1, reserve_in_flight: 1]
      %{gate: start_supervised!({StripeGate, opts})}
    end

    # Asks for a turn, reports it, and holds it until told.
    defp caller(gate, class, tag) do
      test = self()

      spawn(fn ->
        StripeGate.run(gate, class, fn ->
          send(test, {:granted, tag, self()})

          receive do
            :done -> :ok
          end
        end)
      end)
    end

    # Waits until the gate has this many callers queued for a turn.
    defp await_queued(gate, count) do
      eventually(fn ->
        callers = Map.values(:sys.get_state(gate).callers)
        Enum.count(callers, &(&1 != :holding)) == count
      end)
    end

    test "a flood of bids never delays a cancel", %{gate: gate} do
      for n <- 1..200, do: caller(gate, :authorize, {:bid, n})

      # Bids take what isn't reserved and stop: two slots.
      assert_receive {:granted, {:bid, _}, _}
      assert_receive {:granted, {:bid, _}, _}
      refute_receive {:granted, {:bid, _}, _}, 50

      caller(gate, :cancel, :cancel)
      assert_receive {:granted, :cancel, _}
    end

    test "a waiting cancel goes before the bids queued ahead of it", %{gate: gate} do
      for n <- 1..10, do: caller(gate, :authorize, {:bid, n})
      assert_receive {:granted, {:bid, _}, first}
      assert_receive {:granted, {:bid, _}, _}

      # The third slot, then none: this cancel has to queue.
      caller(gate, :cancel, :first_cancel)
      assert_receive {:granted, :first_cancel, _}
      caller(gate, :cancel, :second_cancel)
      refute_receive {:granted, :second_cancel, _}, 50

      send(first, :done)
      assert_receive {:granted, :second_cancel, _}
    end

    test "a caller that dies gives its turn back, queued or not", %{gate: gate} do
      # Each step waits for the gate, as spawned callers ask in no fixed order.
      holder = caller(gate, :authorize, :a)
      caller(gate, :authorize, :b)
      assert_receive {:granted, :a, _}
      assert_receive {:granted, :b, _}
      queued = caller(gate, :authorize, :queued)
      await_queued(gate, 1)
      caller(gate, :authorize, :next)
      await_queued(gate, 2)

      # Gone before a slot frees, or it could take the turn and the last token.
      Process.exit(queued, :kill)
      await_queued(gate, 1)
      Process.exit(holder, :kill)

      assert_receive {:granted, :next, _}
      refute_received {:granted, :queued, _}
    end
  end
end
