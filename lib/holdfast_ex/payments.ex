defmodule HoldfastEx.Payments do
  @moduledoc """
  What an auction asks of a payment provider (spec §4), and the one error
  taxonomy every adapter maps its answers to.

  `authorize/1` answers one of:

    * `{:ok, payment_intent_id, amount_capturable}`: the hold exists.
    * `{:error, reason}`: final. A decline code (a string), `:authentication_required`,
      or `:processing_error` (a replayed `500` that left no hold).
    * `{:transient, reason}`: nothing is known yet. Ask again with the same key.
      A lost connection, a `429`, or the key still in flight (`409`).

  Anything else is a bug and raises.

  Cancel and capture are `:ok` once the intent is in the wanted state, however it
  got there, and `{:error, reason}` otherwise: HoldKeeper tries again.
  """

  alias HoldfastEx.Auction

  @type request :: %{
          auction_id: Ecto.UUID.t(),
          bid_id: String.t(),
          user_id: String.t(),
          amount: pos_integer(),
          placed_at: DateTime.t()
        }

  @typedoc "A live hold: money still reserved."
  @type hold :: %{id: String.t(), bid_id: String.t(), auction_id: String.t()}

  @doc "Places a hold for one bid. The bid id is the idempotency key."
  @callback authorize(request()) :: Auction.authorization_result() | {:transient, term()}

  @doc "Releases a hold."
  @callback cancel(payment_intent_id :: String.t()) :: :ok | {:error, String.t()}

  @callback capture(payment_intent_id :: String.t(), amount :: pos_integer()) ::
              :ok | {:error, String.t()}

  @doc "Every live hold placed for this app's bids."
  @callback list_holds() :: {:ok, [hold()]} | {:error, String.t()}

  @doc "The configured adapter."
  @spec adapter() :: module()
  def adapter, do: Application.fetch_env!(:holdfast_ex, :payments)

  @doc "Refuses to start on anything but Stripe test-mode keys (spec §5, §9)."
  @spec check_config!() :: :ok
  def check_config! do
    if adapter() == HoldfastEx.Payments.Stripe do
      require_prefix!(:stripe_secret_key, "STRIPE_SECRET_KEY", "sk_test_")
      require_prefix!(:stripe_publishable_key, "STRIPE_PUBLISHABLE_KEY", "pk_test_")
    end

    :ok
  end

  # Never echo the value: only say what it isn't.
  defp require_prefix!(key, name, prefix) do
    value = Application.get_env(:holdfast_ex, key)

    if not (is_binary(value) and String.starts_with?(value, prefix)) do
      raise ArgumentError, "#{name} must be a test-mode key (#{prefix}...)"
    end
  end
end
