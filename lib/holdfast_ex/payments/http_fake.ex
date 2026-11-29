defmodule HoldfastEx.Payments.HttpFake do
  @moduledoc """
  Holdfast's shared Stripe fake, spoken to in its own small protocol (spec §4):
  `POST /authorize`, `/cancel` and `/capture`, and `GET /audit`. One service for
  every node, as Stripe is. A `503` is its lost response or key in flight.

  `FAKE_PAYMENTS_URL` says where it is. Calls go through the gate like Stripe's.
  """

  @behaviour HoldfastEx.Payments

  alias HoldfastEx.Payments.Stripe.Client
  alias HoldfastEx.StripeGate

  @receive_timeout 20_000
  @statuses %{"requires_capture" => :held, "canceled" => :canceled, "succeeded" => :captured}

  @impl true
  def authorize(request) do
    body = %{
      idempotencyKey: request.bid_id,
      userId: request.user_id,
      amount: request.amount,
      metadata: %{bidId: request.bid_id, auctionId: request.auction_id}
    }

    case call(:authorize, :post, "/authorize", body) do
      {:ok, %{"ok" => true, "paymentIntentId" => id, "amountCapturable" => capturable}} ->
        {:ok, id, capturable}

      {:ok, %{"ok" => false, "reason" => reason}} ->
        {:error, reason(reason)}

      {:error, reason} ->
        {:transient, reason}
    end
  end

  # Two of the fake's reasons are our own rules' names.
  defp reason("processing_error"), do: :processing_error
  defp reason("authentication_required"), do: :authentication_required
  defp reason(code), do: code

  @impl true
  def cancel(intent) do
    body = %{paymentIntentId: intent, idempotencyKey: Client.attempt_key("cancel:#{intent}")}
    effect(:cancel, "/cancel", body)
  end

  @impl true
  def capture(intent, amount) do
    key = Client.attempt_key("capture:#{intent}")
    effect(:capture, "/capture", %{paymentIntentId: intent, amount: amount, idempotencyKey: key})
  end

  defp effect(class, path, body) do
    case call(class, :post, path, body) do
      {:ok, %{"ok" => true}} -> :ok
      {:ok, %{"ok" => false, "reason" => reason}} -> {:error, reason}
      {:error, reason} -> {:error, to_string(reason)}
    end
  end

  @impl true
  def list_holds do
    case audit() do
      {:ok, intents} ->
        {:ok, for(%{status: :held} = intent <- intents, do: Map.delete(intent, :status))}

      {:error, reason} ->
        {:error, to_string(reason)}
    end
  end

  @doc "Every intent the fake has, in any state."
  def audit do
    with {:ok, body} <- call(:list, :get, "/audit", nil), do: {:ok, intents(body)}
  end

  @doc "The intents in the body of `GET /audit`, which the checker reads itself."
  def intents(%{"intents" => intents}) do
    for %{"id" => id, "status" => status, "metadata" => metadata} <- intents do
      %{
        id: id,
        status: Map.fetch!(@statuses, status),
        bid_id: metadata["bidId"],
        auction_id: metadata["auctionId"]
      }
    end
  end

  # `{:error, reason}`: no answer that says what happened.
  defp call(class, method, path, body) do
    url = Application.fetch_env!(:holdfast_ex, :fake_payments_url)

    options =
      [
        method: method,
        url: String.trim_trailing(url, "/") <> path,
        retry: false,
        redirect: false,
        decode_body: false,
        receive_timeout: @receive_timeout
      ] ++ if(body, do: [json: body], else: [])

    case StripeGate.run(class, fn -> Req.request(options) end) do
      {:ok, %{status: 200, body: body}} -> {:ok, JSON.decode!(body)}
      {:ok, %{status: status}} when status >= 500 -> {:error, :unavailable}
      {:ok, %{status: status}} -> raise "the fake answered #{status} to #{path}"
      {:error, _transport} -> {:error, :connection}
    end
  end
end
