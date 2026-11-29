defmodule HoldfastEx.Web.StripeSignature do
  @moduledoc """
  Stripe's webhook signature (spec §9, docs.stripe.com/webhooks/signature): the
  `Stripe-Signature` header holds a time `t` and one or more `v1`, each an
  HMAC-SHA256 of `t.body` with the endpoint's secret, over the raw body.
  """

  @tolerance_seconds 300

  @spec valid?(String.t() | nil, binary(), String.t(), integer()) :: boolean()
  def valid?(header, body, secret, now \\ System.os_time(:second))

  def valid?(header, body, secret, now) when is_binary(header) do
    pairs =
      for part <- String.split(header, ","),
          [name, value] <- [String.split(part, "=", parts: 2)],
          do: {String.trim(name), value}

    with {"t", time} <- List.keyfind(pairs, "t", 0),
         {seconds, ""} <- Integer.parse(time),
         true <- abs(now - seconds) <= @tolerance_seconds do
      expected = sign(time, body, secret)
      # Several while a secret is being rolled: one match is enough.
      Enum.any?(pairs, fn {name, value} -> name == "v1" and same?(value, expected) end)
    else
      _ -> false
    end
  end

  def valid?(nil, _body, _secret, _now), do: false

  @spec sign(String.t(), binary(), String.t()) :: String.t()
  def sign(time, body, secret),
    do: :hmac |> :crypto.mac(:sha256, secret, [time, ".", body]) |> Base.encode16(case: :lower)

  # In constant time.
  defp same?(a, b), do: byte_size(a) == byte_size(b) and :crypto.hash_equals(a, b)
end
