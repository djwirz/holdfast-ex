defmodule HoldfastEx.StripeGate.Bucket do
  @moduledoc """
  The gate's arithmetic (ADR 0008), as pure functions of a time in milliseconds.

  A token bucket and an in-flight cap, with part of each kept for money-safety
  calls (cancel, capture, list): a `:bid` call may never take the last
  `reserve_tokens` tokens or the last `reserve_in_flight` slots. A throttle (a
  `429`) halves the rate, which climbs back over `recovery_ms`.
  """

  @enforce_keys [
    :max_rate,
    :rate,
    :burst,
    :tokens,
    :max_in_flight,
    :reserve_tokens,
    :reserve_in_flight,
    :recovery_ms,
    :at
  ]
  defstruct @enforce_keys ++ [in_flight: 0]

  @type kind :: :safety | :bid
  @type t :: %__MODULE__{}

  @doc """
  Options: `:rate` (a second, this node's share), `:burst`, `:max_in_flight`,
  `:reserve_tokens`, `:reserve_in_flight`, `:recovery_ms`.
  """
  @spec new(keyword(), integer()) :: t()
  def new(opts, now) do
    rate = Keyword.fetch!(opts, :rate) / 1
    burst = Keyword.fetch!(opts, :burst)
    max_in_flight = Keyword.fetch!(opts, :max_in_flight)
    reserve_tokens = Keyword.fetch!(opts, :reserve_tokens)
    reserve_in_flight = Keyword.fetch!(opts, :reserve_in_flight)

    # A bid must be able to go at all.
    if rate <= 0 or burst < reserve_tokens + 1 or max_in_flight <= reserve_in_flight do
      raise ArgumentError, "the gate's reserve leaves no room for bids: #{inspect(opts)}"
    end

    %__MODULE__{
      max_rate: rate,
      rate: rate,
      burst: burst,
      tokens: burst / 1,
      max_in_flight: max_in_flight,
      reserve_tokens: reserve_tokens,
      reserve_in_flight: reserve_in_flight,
      recovery_ms: Keyword.get(opts, :recovery_ms, 10_000),
      at: now
    }
  end

  @doc """
  Takes a token and a slot, or says what it is waiting for: so many milliseconds
  for a token, or `:slot` for a call in flight to finish.
  """
  @spec take(t(), kind(), integer()) :: {:ok, t()} | {:wait, pos_integer() | :slot, t()}
  def take(%__MODULE__{} = bucket, kind, now) do
    bucket = refill(bucket, now)
    {kept_tokens, kept_slots} = kept(bucket, kind)
    needed = 1 + kept_tokens

    cond do
      bucket.in_flight >= bucket.max_in_flight - kept_slots ->
        {:wait, :slot, bucket}

      bucket.tokens < needed ->
        {:wait, max(1, ceil((needed - bucket.tokens) * 1_000 / bucket.rate)), bucket}

      true ->
        {:ok, %{bucket | tokens: bucket.tokens - 1, in_flight: bucket.in_flight + 1}}
    end
  end

  @doc "A call finished."
  @spec release(t()) :: t()
  def release(%__MODULE__{in_flight: in_flight} = bucket) when in_flight > 0,
    do: %{bucket | in_flight: in_flight - 1}

  @doc "The provider said too fast: bids wait, and the reserve stays for safety calls."
  @spec throttle(t(), integer()) :: t()
  def throttle(%__MODULE__{} = bucket, now) do
    bucket = refill(bucket, now)

    %{
      bucket
      | rate: max(bucket.rate / 2, bucket.max_rate / 8),
        tokens: min(bucket.tokens, bucket.reserve_tokens / 1)
    }
  end

  defp kept(bucket, :bid), do: {bucket.reserve_tokens, bucket.reserve_in_flight}
  defp kept(_bucket, :safety), do: {0, 0}

  defp refill(%__MODULE__{at: at} = bucket, now) do
    elapsed = max(0, now - at)
    rate = min(bucket.max_rate, bucket.rate + bucket.max_rate * elapsed / bucket.recovery_ms)
    tokens = min(bucket.burst / 1, bucket.tokens + bucket.rate * elapsed / 1_000)
    %{bucket | rate: rate, tokens: tokens, at: max(at, now)}
  end
end
