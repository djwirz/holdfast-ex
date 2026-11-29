defmodule HoldfastEx.Cards do
  @moduledoc """
  Saving a bidder's card with Stripe (spec §5, §6): a Customer, then a
  SetupIntent that Stripe's own form completes in the browser, so card details
  never reach this server. What was saved is read back from Stripe and never
  taken on the client's word.
  """

  alias HoldfastEx.Accounts
  alias HoldfastEx.Payments.Stripe.Client

  require Logger

  @spec start_setup(String.t()) :: {:ok, client_secret :: String.t()} | {:error, :unavailable}
  def start_setup(user_id) do
    with {:ok, customer} <- customer(user_id) do
      form = [
        {"customer", customer},
        {"usage", "off_session"},
        {"allowed_payment_method_types[]", "card"}
      ]

      case Client.request(:card, :post, "/setup_intents", form: form) do
        {:ok, %{status: 200, body: %{"client_secret" => secret}}} -> {:ok, secret}
        other -> unavailable("setup_intents", other)
      end
    end
  end

  # Keyed by user, so two tabs starting at once make one Customer.
  defp customer(user_id) do
    case Accounts.customer_id(user_id) do
      nil -> create_customer(user_id)
      customer -> {:ok, customer}
    end
  end

  defp create_customer(user_id) do
    case Client.request(:card, :post, "/customers",
           form: [{"metadata[holdfast_ex_user_id]", user_id}],
           idempotency_key: "holdfast-ex:customer:#{user_id}"
         ) do
      {:ok, %{status: 200, body: %{"id" => customer}}} ->
        :ok = Accounts.put_customer_id(user_id, customer)
        {:ok, customer}

      other ->
        unavailable("customers", other)
    end
  end

  @doc "Saves the card of a SetupIntent that succeeded for this user's Customer."
  @spec finish_setup(String.t(), String.t()) :: :ok | :refused | {:error, :unavailable}
  def finish_setup(user_id, setup_intent_id) do
    customer = Accounts.customer_id(user_id)

    # The id goes into a URL, so only a SetupIntent's shape gets that far.
    if customer && Regex.match?(~r/\Aseti_[A-Za-z0-9_]+\z/, setup_intent_id),
      do: retrieve(user_id, customer, setup_intent_id),
      else: :refused
  end

  defp retrieve(user_id, customer, setup_intent_id) do
    case Client.request(:card, :get, "/setup_intents/#{setup_intent_id}") do
      {:ok,
       %{
         status: 200,
         body: %{"status" => "succeeded", "customer" => ^customer, "payment_method" => card}
       }}
      when is_binary(card) ->
        Accounts.put_payment_method_id(user_id, card)

      {:ok, %{status: status}} when status in [200, 404] ->
        :refused

      other ->
        unavailable("setup_intents", other)
    end
  end

  # Why, for whoever runs the node. Never Stripe's message: it can quote a key.
  defp unavailable(resource, answer) do
    why =
      case answer do
        {:ok, %{status: status, body: body}} ->
          error = Map.get(body, "error", %{})
          "#{status} type=#{error["type"]} code=#{error["code"]} param=#{error["param"]}"

        {:error, reason} ->
          to_string(reason)
      end

    Logger.warning("card setup: #{resource} failed: #{why}")
    {:error, :unavailable}
  end
end
