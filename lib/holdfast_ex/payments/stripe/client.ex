defmodule HoldfastEx.Payments.Stripe.Client do
  @moduledoc """
  Every request to Stripe goes through `request/4`: one turn at the gate (ADR
  0008), the test-mode key, a pinned API version, and no retries of its own.

  The key is handed to Req as a function, so it isn't in a request struct that a
  crash report might print.
  """

  alias HoldfastEx.StripeGate

  @api "https://api.stripe.com/v1"
  # Checked against docs.stripe.com/api/versioning on 2026-11-29.
  @version "2026-11-18.endive"
  @receive_timeout 20_000

  @type response :: %{status: pos_integer(), body: map(), headers: map()}

  @doc """
  `class` is the gate's. Options: `:form` (flat pairs) or `:params`, and
  `:idempotency_key`. `{:error, :connection}` means no answer came back, so what
  happened is unknown.
  """
  @spec request(StripeGate.class(), :get | :post, String.t(), keyword()) ::
          {:ok, response()} | {:error, :connection}
  def request(class, method, path, opts \\ []) do
    {key, opts} = Keyword.pop(opts, :idempotency_key)
    headers = [{"stripe-version", @version}] ++ if(key, do: [{"idempotency-key", key}], else: [])

    options =
      [
        method: method,
        url: @api <> path,
        headers: headers,
        auth: fn -> {:bearer, Application.fetch_env!(:holdfast_ex, :stripe_secret_key)} end,
        retry: false,
        redirect: false,
        decode_body: false,
        receive_timeout: @receive_timeout
      ] ++ opts ++ Application.get_env(:holdfast_ex, :stripe_req_options, [])

    case StripeGate.run(class, fn -> Req.request(options) end) do
      {:ok, %Req.Response{status: status} = response} ->
        if status == 429, do: StripeGate.throttle()
        {:ok, %{status: status, body: decode(response.body), headers: response.headers}}

      {:error, _transport} ->
        {:error, :connection}
    end
  end

  # A proxy's error page isn't JSON; the status still says what happened.
  defp decode(body) do
    case JSON.decode(body) do
      {:ok, %{} = decoded} -> decoded
      _ -> %{}
    end
  end

  @doc "A random idempotency key for one attempt at an effect."
  @spec attempt_key(String.t()) :: String.t()
  def attempt_key(prefix),
    do: "#{prefix}:#{Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)}"
end
