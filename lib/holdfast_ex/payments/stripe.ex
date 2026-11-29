defmodule HoldfastEx.Payments.Stripe do
  @moduledoc """
  Stripe in test mode (ADR 0010, spec §5): one manual-capture PaymentIntent per
  bid, confirmed off session with the bidder's saved card, with the bid id as the
  idempotency key.

  Two answers need more than the key. A `500` is saved by Stripe and replayed, so
  retrying can't help: the hold, if one was made, is looked up by the bid id in
  its metadata. And Stripe may forget a key after a day, so a bid older than that
  is only ever looked up, never created again (invariant 5).

  The metadata names are ours alone, so another app on the same test account
  doesn't take our intents for its own.
  """

  @behaviour HoldfastEx.Payments

  alias HoldfastEx.Accounts
  alias HoldfastEx.Payments.Stripe.Client

  @bid_key "holdfast_ex_bid_id"
  @auction_key "holdfast_ex_auction_id"
  @key_lifetime_seconds 23 * 60 * 60
  # The longest a card hold lasts (docs.stripe.com, 2026-11-29).
  @hold_lifetime_seconds 7 * 24 * 60 * 60
  @clock_skew_seconds 300

  @doc "The metadata name an intent's auction is under, for the webhook."
  def auction_key, do: @auction_key

  @impl true
  def authorize(request) do
    case card(request.user_id) do
      nil ->
        {:error, "no_payment_method"}

      card ->
        if DateTime.diff(DateTime.utc_now(), request.placed_at) > @key_lifetime_seconds,
          do: look_up(card, request),
          else: create(card, request)
    end
  end

  defp card(user_id) do
    lookup = Application.get_env(:holdfast_ex, :stripe_card_for, &Accounts.saved_card/1)
    lookup.(user_id)
  end

  defp create(card, request) do
    form = [
      {"amount", request.amount},
      {"currency", "usd"},
      {"customer", card.customer_id},
      {"payment_method", card.payment_method_id},
      # Cards only. The older `payment_method_types` is refused at this version.
      {"allowed_payment_method_types[]", "card"},
      {"capture_method", "manual"},
      {"confirm", true},
      # Nobody is there to pass a challenge: such a card is refused (spec §2).
      {"off_session", true},
      {"metadata[#{@bid_key}]", request.bid_id},
      {"metadata[#{@auction_key}]", request.auction_id}
    ]

    case Client.request(:authorize, :post, "/payment_intents",
           form: form,
           idempotency_key: request.bid_id
         ) do
      {:ok, response} -> authorized(response, card, request)
      {:error, :connection} -> {:transient, :connection}
    end
  end

  defp authorized(%{status: 200, body: intent}, _card, _request), do: held(intent)

  # The same key is still being worked on.
  defp authorized(%{status: 409}, _card, _request), do: {:transient, :key_in_flight}
  defp authorized(%{status: 429}, _card, _request), do: {:transient, :rate_limited}

  defp authorized(%{status: 402, body: %{"error" => error}}, _card, _request),
    do: {:error, decline(error)}

  # A saved `500`, or one Stripe doesn't ask us to retry: the request ran to the
  # end, so any hold it made exists by now.
  defp authorized(%{status: 500} = response, card, request) do
    if header(response, "stripe-should-retry") == "true" and
         header(response, "idempotent-replayed") != "true",
       do: {:transient, :server_error},
       else: look_up(card, request)
  end

  defp authorized(%{status: status}, _card, _request) when status > 500,
    do: {:transient, {:status, status}}

  # The key was first used with other parameters: the saved card changed between
  # two attempts. What the first one did is what counts.
  defp authorized(%{body: %{"error" => %{"type" => "idempotency_error"}}}, card, request) do
    case look_up(card, request) do
      {:error, :processing_error} -> raise "stripe: idempotency_error, and no hold for the bid"
      found_or_unknown -> found_or_unknown
    end
  end

  # Refusals about this bid or this card, which a retry would only repeat.
  defp authorized(%{status: 400, body: %{"error" => %{"code" => code}}}, _card, _request)
       when code in ["amount_too_small", "amount_too_large", "resource_missing"],
       do: {:error, code}

  # Our mistake or our configuration. The message is left out: it can quote a key.
  defp authorized(%{status: status, body: body}, _card, _request) do
    error = Map.get(body, "error", %{})

    raise "stripe: unexpected #{status} type=#{error["type"]} code=#{error["code"]} " <>
            "param=#{error["param"]}"
  end

  defp held(%{"status" => "requires_capture", "id" => id, "amount_capturable" => capturable}),
    do: {:ok, id, capturable}

  # No hold. The intent is cancelled so nothing is left half done.
  defp held(%{"id" => id, "status" => status}) do
    _ = cancel(id)

    {:error,
     if(status == "requires_action", do: :authentication_required, else: :processing_error)}
  end

  defp decline(%{"code" => "authentication_required"}), do: :authentication_required
  defp decline(error), do: error["decline_code"] || error["code"] || "card_declined"

  defp header(response, name), do: response.headers |> Map.get(name, []) |> List.first()

  # List, not Search: Search can lag, and the hold may be seconds old.
  defp look_up(card, %{bid_id: bid_id, placed_at: placed_at}) do
    since = DateTime.to_unix(placed_at) - @clock_skew_seconds

    case list([{"customer", card.customer_id}, {"created[gte]", since}]) do
      {:ok, intents} ->
        found =
          Enum.find(
            intents,
            &(&1["metadata"][@bid_key] == bid_id and &1["status"] == "requires_capture")
          )

        if found, do: held(found), else: {:error, :processing_error}

      {:error, reason} ->
        {:transient, reason}
    end
  end

  defp list(params, after_id \\ nil, collected \\ []) do
    page = [{"limit", 100}] ++ if(after_id, do: [{"starting_after", after_id}], else: [])

    case Client.request(:list, :get, "/payment_intents", params: params ++ page) do
      {:ok, %{status: 200, body: %{"data" => data, "has_more" => more?}}} ->
        collected = collected ++ data

        if more? and data != [],
          do: list(params, List.last(data)["id"], collected),
          else: {:ok, collected}

      {:ok, %{status: status}} ->
        {:error, "status_#{status}"}

      {:error, :connection} ->
        {:error, "connection"}
    end
  end

  @impl true
  def cancel(intent), do: effect(:cancel, intent, [], "canceled")

  @impl true
  def capture(intent, amount),
    do: effect(:capture, intent, [{"amount_to_capture", amount}], "succeeded")

  # A key per attempt, so a saved error can't block the next one.
  defp effect(operation, intent, form, wanted) do
    path = "/payment_intents/#{encode(intent)}/#{operation}"
    key = Client.attempt_key("#{operation}:#{intent}")

    case Client.request(operation, :post, path, form: form, idempotency_key: key) do
      {:ok, %{status: 200}} ->
        :ok

      {:ok, %{body: %{"error" => %{"code" => "payment_intent_unexpected_state"}}}} ->
        landed(intent, wanted)

      {:ok, %{status: status, body: body}} ->
        {:error, get_in(body, ["error", "code"]) || "status_#{status}"}

      {:error, :connection} ->
        {:error, "connection"}
    end
  end

  # Wrong state: if it is already the wanted one, an earlier attempt did it.
  defp landed(intent, wanted) do
    case Client.request(:list, :get, "/payment_intents/#{encode(intent)}") do
      {:ok, %{status: 200, body: %{"status" => ^wanted}}} -> :ok
      {:ok, %{status: 200, body: %{"status" => status}}} -> {:error, status}
      _ -> {:error, "unknown_state"}
    end
  end

  defp encode(id), do: URI.encode(id, &URI.char_unreserved?/1)

  @impl true
  def list_holds do
    since = System.os_time(:second) - @hold_lifetime_seconds

    with {:ok, intents} <- list([{"created[gte]", since}]) do
      holds =
        for %{"status" => "requires_capture", "id" => id, "metadata" => metadata} <- intents,
            %{@bid_key => bid_id, @auction_key => auction_id} <- [metadata] do
          %{id: id, bid_id: bid_id, auction_id: auction_id}
        end

      {:ok, holds}
    end
  end
end
