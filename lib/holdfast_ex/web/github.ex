defmodule HoldfastEx.Web.GitHub do
  @moduledoc """
  GitHub's OAuth web flow, as far as sign-in needs it (ADR 0020): the address to
  send a browser to, the code exchanged for a token, and one read of the public
  profile. No scope is asked for. The token is used once and never stored.

  Checked against docs.github.com on 2026-11-29: `state` and PKCE (`S256` only)
  with the client secret still required.

  Failures are logged by status or kind only, since a request or a body could
  carry the client secret or the token.
  """

  require Logger

  @authorize "https://github.com/login/oauth/authorize"
  @token "https://github.com/login/oauth/access_token"
  @user "https://api.github.com/user"
  @api_version "2026-03-10"
  @user_agent "holdfast-ex"

  @doc "Sign-in is offered only with both halves of an OAuth app."
  def configured?, do: client_id() != nil and secret() != nil

  @doc "Where to send the browser. `verifier` stays with us."
  def authorize_url(state, verifier, redirect_uri) do
    query =
      URI.encode_query(%{
        client_id: client_id(),
        redirect_uri: redirect_uri,
        state: state,
        code_challenge: challenge(verifier),
        code_challenge_method: "S256"
      })

    @authorize <> "?" <> query
  end

  def challenge(verifier),
    do: Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

  @doc """
  Who the code stands for: GitHub's numeric id, which never changes, and the login.
  `:refused` when GitHub won't take the code, `:unavailable` when it can't be asked.
  """
  @spec identify(String.t(), String.t(), String.t()) ::
          {:ok, %{id: pos_integer(), login: String.t()}} | :refused | {:error, :unavailable}
  def identify(code, verifier, redirect_uri) do
    with {:ok, token} <- exchange(code, verifier, redirect_uri), do: profile(token)
  end

  defp exchange(code, verifier, redirect_uri) do
    form = [
      client_id: client_id(),
      client_secret: secret(),
      code: code,
      redirect_uri: redirect_uri,
      code_verifier: verifier
    ]

    case request(method: :post, url: @token, form: form, headers: [accept: "application/json"]) do
      {:ok, %{status: 200, body: %{"access_token" => token}}} when is_binary(token) ->
        {:ok, token}

      # A code GitHub won't take can come back as a 200 with an `error`.
      {:ok, %{status: status, body: %{"error" => error}}} when status in [200, 400, 401] ->
        Logger.info("github refused a sign-in code: #{safe(error)}")
        :refused

      other ->
        unavailable("token", other)
    end
  end

  defp profile(token) do
    headers = [
      accept: "application/vnd.github+json",
      "x-github-api-version": @api_version
    ]

    case request(method: :get, url: @user, headers: headers, auth: {:bearer, token}) do
      {:ok, %{status: 200, body: %{"id" => id, "login" => login}}}
      when is_integer(id) and is_binary(login) ->
        {:ok, %{id: id, login: login}}

      other ->
        unavailable("user", other)
    end
  end

  defp request(options) do
    base = [retry: false, redirect: false, receive_timeout: 10_000, user_agent: @user_agent]

    base
    |> Keyword.merge(options)
    |> Keyword.merge(Application.get_env(:holdfast_ex, :github_req_options, []))
    |> Req.request()
  end

  # The status or the reason only: a body or a request could carry the secret.
  defp unavailable(call, answer) do
    why =
      case answer do
        {:ok, %{status: status}} -> "status #{status}"
        {:error, %{__struct__: kind}} -> inspect(kind)
      end

    Logger.warning("github #{call} failed: #{why}")
    {:error, :unavailable}
  end

  # An OAuth error code is a short word. Anything else isn't printed.
  defp safe(error) when is_binary(error) do
    if Regex.match?(~r/\A[a-z_]{1,64}\z/, error), do: error, else: "unrecognized"
  end

  defp safe(_error), do: "unrecognized"

  defp client_id, do: Application.get_env(:holdfast_ex, :github_client_id)
  defp secret, do: Application.get_env(:holdfast_ex, :github_client_secret)
end
