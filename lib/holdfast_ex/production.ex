defmodule HoldfastEx.Production do
  @moduledoc """
  What a production node refuses to start without (spec §9, ADR 0020). Nothing
  here echoes a value: a setting is only said to be missing or wrong.
  """

  @min_alias_key 32

  @spec check_config!(keyword()) :: :ok
  def check_config!(env \\ Application.get_all_env(:holdfast_ex)) do
    case env[:production] && problems(env) do
      [_ | _] = problems -> raise ArgumentError, Enum.join(problems, "; ")
      _ -> :ok
    end
  end

  @doc "What is wrong with these settings for production, if anything."
  @spec problems(keyword()) :: [String.t()]
  def problems(env) do
    [
      {https_origin?(env[:app_origin]),
       "APP_ORIGIN must be an https origin, with no path or trailing slash"},
      {env[:dev_sign_in] == false, "dev sign-in must be off"},
      {env[:secure_cookies] == true, "cookies must be Secure"},
      {env[:payments] == HoldfastEx.Payments.Stripe,
       "STRIPE_SECRET_KEY and STRIPE_PUBLISHABLE_KEY (test mode) must be set"},
      {present?(env[:github_client_id]) and present?(env[:github_client_secret]),
       "GITHUB_CLIENT_ID and GITHUB_CLIENT_SECRET must be set"},
      {is_binary(env[:alias_key]) and byte_size(env[:alias_key]) >= @min_alias_key,
       "ALIAS_KEY must be at least #{@min_alias_key} characters"}
    ]
    |> Enum.reject(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp https_origin?(origin) when is_binary(origin) do
    uri = URI.parse(origin)
    uri.scheme == "https" and present?(uri.host) and uri.path == nil and uri.query == nil
  end

  defp https_origin?(_), do: false

  defp present?(value), do: is_binary(value) and value != ""
end
