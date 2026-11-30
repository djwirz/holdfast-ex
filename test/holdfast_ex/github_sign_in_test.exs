defmodule HoldfastEx.GitHubSignInTest do
  @moduledoc """
  GitHub sign-in (ADR 0020) with GitHub stubbed: `state`, PKCE, the user kept by
  GitHub's id, and nothing signed in when anything is off.
  """

  use HoldfastEx.Test.DBCase, async: false

  import HoldfastEx.Test.HTTP

  alias HoldfastEx.Repo
  alias HoldfastEx.Web.GitHub

  @moduletag capture_log: true

  @settings [
    github_client_id: "test-client-id",
    github_client_secret: "test-client-secret",
    github_req_options: [plug: {Req.Test, __MODULE__}]
  ]

  setup do
    Enum.each(@settings, fn {key, value} -> Application.put_env(:holdfast_ex, key, value) end)

    on_exit(fn ->
      for {key, _} <- @settings, do: Application.delete_env(:holdfast_ex, key)
    end)

    Req.Test.set_req_test_to_shared()
    on_exit(fn -> Req.Test.set_req_test_to_private() end)
    %{base: start_server()}
  end

  # A GitHub that takes `good-code` and says it is `user`.
  defp github(user \\ %{"id" => 7, "login" => "Ann-1"}) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      form = URI.decode_query(body)
      send(test, {:github, conn.method, conn.host, conn.request_path, form, conn.req_headers})

      case {conn.request_path, form} do
        {"/login/oauth/access_token", %{"code" => "good-code"}} ->
          Req.Test.json(conn, %{"access_token" => "gho_test", "token_type" => "bearer"})

        {"/login/oauth/access_token", _} ->
          Req.Test.json(conn, %{"error" => "bad_verification_code"})

        {"/user", _} ->
          Req.Test.json(conn, user)
      end
    end)
  end

  # Starts a sign-in: the cookie that waits, and what GitHub was asked.
  defp start(base) do
    response = request(base, :get, "/api/auth/github")
    assert response.status == 302
    location = URI.parse(response.headers["location"])

    assert "#{location.scheme}://#{location.host}#{location.path}" ==
             "https://github.com/login/oauth/authorize"

    set_cookie = response.headers["set-cookie"]
    [cookie | _] = String.split(set_cookie, ";")
    %{cookie: cookie, set_cookie: set_cookie, query: URI.decode_query(location.query)}
  end

  defp callback(base, query, cookie),
    do:
      request(base, :get, "/api/auth/github/callback?" <> URI.encode_query(query), cookie: cookie)

  defp session_cookie(response) do
    Enum.find_value(response.cookies, fn set ->
      with [cookie] <- Regex.run(~r/\Aholdfast_session=[^;]+/, set), do: cookie
    end)
  end

  defp users, do: Repo.query!("SELECT login, dev, github_id FROM users ORDER BY login").rows

  test "the page is told, and the browser is sent with state and PKCE, asking no scope",
       %{base: base} do
    assert request(base, :get, "/api/config").json["githubSignIn"] == true

    %{query: query, set_cookie: set_cookie, cookie: cookie} = start(base)
    "__Host-holdfast_oauth=" <> value = cookie
    [state, verifier] = String.split(value, ".")

    assert query == %{
             "client_id" => "test-client-id",
             "redirect_uri" => "http://localhost:3000/api/auth/github/callback",
             "state" => state,
             "code_challenge" => GitHub.challenge(verifier),
             "code_challenge_method" => "S256"
           }

    for attribute <- ["HttpOnly", "secure", "SameSite=Lax", "path=/", "max-age=600"] do
      assert String.downcase(set_cookie) =~ String.downcase(attribute)
    end

    refute String.downcase(set_cookie) =~ "domain"
  end

  test "signs in by GitHub's id, and follows a renamed login", %{base: base} do
    github()
    %{query: %{"state" => state}, cookie: cookie} = start(base)
    "__Host-holdfast_oauth=" <> value = cookie
    [_, verifier] = String.split(value, ".")

    response = callback(base, %{code: "good-code", state: state}, cookie)
    assert response.status == 302
    assert response.headers["location"] == "/"
    # The waiting cookie is spent.
    assert Enum.any?(response.cookies, &(&1 =~ ~r/\A__Host-holdfast_oauth=;.*max-age=0/i))

    session = session_cookie(response)
    assert request(base, :get, "/api/me", cookie: session).json["user"] == %{"login" => "Ann-1"}
    assert users() == [["Ann-1", false, 7]]

    assert_received {:github, "POST", "github.com", _, form, _}
    assert form["code_verifier"] == verifier
    assert form["client_secret"] == "test-client-secret"
    assert_received {:github, "GET", "api.github.com", "/user", _, headers}
    assert {"authorization", "Bearer gho_test"} in headers
    assert {"user-agent", "holdfast-ex"} in headers

    # The same person under a new name is still one user.
    github(%{"id" => 7, "login" => "ann-renamed"})
    %{query: %{"state" => state}, cookie: cookie} = start(base)
    assert callback(base, %{code: "good-code", state: state}, cookie).status == 302
    assert users() == [["ann-renamed", false, 7]]
  end

  test "a dev login of the same name is somebody else", %{base: base} do
    _ = sign_in(base, "Ann-1")
    github()
    %{query: %{"state" => state}, cookie: cookie} = start(base)
    assert callback(base, %{code: "good-code", state: state}, cookie).status == 302
    assert Enum.sort(users()) == [["Ann-1", false, 7], ["Ann-1", true, nil]]
  end

  test "signs nobody in without the right state, and never asks GitHub", %{base: base} do
    github()
    %{query: %{"state" => state}, cookie: cookie} = start(base)

    for {query, cookie} <- [
          {%{code: "good-code", state: "forged"}, cookie},
          {%{code: "good-code"}, cookie},
          {%{code: "good-code", state: state}, nil},
          {%{code: "good-code", state: state}, "__Host-holdfast_oauth=nonsense"}
        ] do
      response = callback(base, query, cookie)
      assert response.status == 400
      assert session_cookie(response) == nil
    end

    refute_received {:github, _, _, _, _, _}
    assert users() == []
  end

  test "a refused code, a visitor who says no, and a GitHub that is down", %{base: base} do
    github()
    %{query: %{"state" => state}, cookie: cookie} = start(base)

    assert callback(base, %{code: "bad-code", state: state}, cookie).status == 400

    response = callback(base, %{error: "access_denied", state: state}, cookie)
    assert {response.status, response.headers["location"]} == {302, "/"}
    assert session_cookie(response) == nil

    Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))
    assert callback(base, %{code: "good-code", state: state}, cookie).status == 503
    assert users() == []
  end

  test "is not there without an OAuth app", %{base: base} do
    Application.delete_env(:holdfast_ex, :github_client_secret)
    assert request(base, :get, "/api/auth/github").status == 404
    assert request(base, :get, "/api/auth/github/callback?code=x&state=y").status == 404
  end

  test "limits tries by the proxy's header only when told to", %{base: base} do
    old = Application.fetch_env!(:holdfast_ex, :auth_rate_limit)
    Application.put_env(:holdfast_ex, :auth_rate_limit, {1, 60_000})
    HoldfastEx.RateLimit.reset()

    on_exit(fn ->
      Application.put_env(:holdfast_ex, :auth_rate_limit, old)
      Application.put_env(:holdfast_ex, :client_ip_header, nil)
    end)

    from = fn address ->
      request(base, :get, "/api/auth/github", headers: [{"x-real-ip", address}]).status
    end

    # Not named: a caller can't buy itself a fresh limit with a header.
    assert from.("10.0.0.1") == 302
    assert from.("10.0.0.2") == 429

    Application.put_env(:holdfast_ex, :client_ip_header, "x-real-ip")
    HoldfastEx.RateLimit.reset()
    assert from.("10.0.0.1") == 302
    assert from.("10.0.0.2") == 302
    assert from.("10.0.0.1") == 429
  end
end
