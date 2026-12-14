defmodule HoldfastEx.Web.Router do
  @moduledoc """
  The contract (spec §6). Errors are always `{error, message}`, with nothing
  internal in them.
  """

  use Plug.Router
  use Plug.ErrorHandler

  alias HoldfastEx.Accounts
  alias HoldfastEx.Alias
  alias HoldfastEx.Auctions
  alias HoldfastEx.Cards
  alias HoldfastEx.EventStore
  alias HoldfastEx.HoldKeeper
  alias HoldfastEx.Payments
  alias HoldfastEx.PublicView
  alias HoldfastEx.RateLimit
  alias HoldfastEx.Trace
  alias HoldfastEx.Web.GitHub
  alias HoldfastEx.Web.SSE
  alias HoldfastEx.Web.StripeSignature

  @cookie "holdfast_session"
  # Stripe's largest PaymentIntent amount: eight digits of cents.
  @max_amount 99_999_999
  @max_key_length 100
  @max_body_bytes 1_000
  # Stripe's events are a few kilobytes.
  @max_webhook_bytes 256_000

  # In every log line this request's process writes.
  plug(Plug.RequestId)
  plug(Plug.Head)
  plug(:check_origin)
  plug(:match)
  plug(:dispatch)

  get "/api/config" do
    card_required = card_required?()

    json(conn, 200, %{
      githubSignIn: GitHub.configured?(),
      devSignIn: env(:dev_sign_in),
      cardRequired: card_required,
      stripePublishableKey: if(card_required, do: env(:stripe_publishable_key))
    })
  end

  post "/api/auth/dev" do
    cond do
      not env(:dev_sign_in) ->
        not_found(conn)

      not RateLimit.allow?({:auth, client(conn)}, env(:auth_rate_limit)) ->
        too_many(conn)

      true ->
        case body(conn) do
          {%{"login" => login}, conn} when is_binary(login) -> sign_in(conn, login)
          {_other, conn} -> bad_login(conn)
        end
    end
  end

  # GitHub sign-in (ADR 0020). Both are page visits, so they redirect.
  get "/api/auth/github" do
    github_route(conn, &start_github/1)
  end

  get "/api/auth/github/callback" do
    github_route(conn, &finish_github/1)
  end

  post "/api/auth/logout" do
    conn = fetch_cookies(conn)
    :ok = Accounts.sign_out(conn.req_cookies[@cookie])

    conn
    |> delete_resp_cookie(@cookie, cookie_options())
    |> send_resp(204, "")
  end

  get "/api/me" do
    signed_in(conn, "sign in first", fn conn, user ->
      json(conn, 200, %{
        user: %{login: user.login},
        hasCard: Accounts.saved_card(user.id) != nil,
        cardRequired: card_required?()
      })
    end)
  end

  # Card setup exists only with real Stripe (spec §6).
  post "/api/me/card/setup" do
    card_route(conn, fn conn, user ->
      case Cards.start_setup(user.id) do
        {:ok, secret} -> json(conn, 200, %{clientSecret: secret})
        {:error, :unavailable} -> unavailable(conn)
      end
    end)
  end

  post "/api/me/card" do
    card_route(conn, fn conn, user ->
      case body(conn) do
        {%{"setupIntentId" => id}, conn} when is_binary(id) -> finish_card(conn, user, id)
        {_other, conn} -> error(conn, 400, "bad_request", "a setupIntentId is required")
      end
    end)
  end

  post "/api/stripe/webhook" do
    case Application.get_env(:holdfast_ex, :stripe_webhook_secret) do
      nil -> not_found(conn)
      secret -> webhook(conn, secret)
    end
  end

  get "/api/auctions" do
    json(conn, 200, %{auctions: EventStore.list_auctions()})
  end

  get "/api/auctions/:id" do
    case Auctions.view(id) do
      {:ok, view} ->
        {conn, user} = current_user(conn)
        you = user && Alias.of(id, user.id)
        json(conn, 200, PublicView.snapshot(view, DateTime.utc_now(), you))

      {:error, :not_found} ->
        error(conn, 404, "not_found", "no such auction")

      {:error, :unavailable} ->
        unavailable(conn)
    end
  end

  get "/api/auctions/:id/events" do
    {conn, user} = current_user(conn)

    case SSE.stream(conn, id, user) do
      {:ok, conn} -> conn
      {:error, :not_found} -> error(conn, 404, "not_found", "no such auction")
      {:error, :unavailable} -> unavailable(conn)
    end
  end

  # The one request that starts a trace (spec §8).
  post "/api/auctions/:id/bids" do
    attributes = %{"http.request.method": "POST", "http.route": "/api/auctions/:id/bids"}

    Trace.root("POST /api/auctions/:id/bids", attributes, fn ->
      conn = signed_in(conn, "sign in to bid", fn conn, user -> place_bid(conn, id, user) end)
      Trace.set(%{"http.response.status_code": conn.status})
      conn
    end)
  end

  get "/api/bids/:id" do
    signed_in(conn, "sign in first", fn conn, user ->
      # Someone else's bid is "not found", so its existence isn't confirmed.
      with {:ok, ^id} <- Ecto.UUID.cast(id),
           %{user_id: owner, auction_id: auction_id} when owner == user.id <-
             EventStore.bid_owner(id) do
        json(conn, 200, %{bid: read_bid(auction_id, id)})
      else
        _ -> error(conn, 404, "not_found", "no such bid")
      end
    end)
  end

  # For the host: it sends traffic to a new deploy only once this answers.
  get "/healthz" do
    case HoldfastEx.Repo.query("SELECT 1") do
      {:ok, _} -> send_resp(conn, 200, "ok")
      {:error, _} -> unavailable(conn)
    end
  end

  # The page is holdfast-web's, on the app's origin (ADR 0023), so a visit here
  # is sent there. Anything under /api stays a JSON 404.
  get "/*path" do
    case path do
      ["api" | _] -> not_found(conn)
      _ -> to_page(conn)
    end
  end

  match _ do
    not_found(conn)
  end

  # -- bids ------------------------------------------------------------------

  defp place_bid(conn, auction_id, user) do
    with true <- RateLimit.allow?({:bid, user.id}, env(:bid_rate_limit)) || :rate_limited,
         {:ok, ^auction_id} <- Ecto.UUID.cast(auction_id),
         {:ok, key} <- idempotency_key(conn),
         {%{"amount" => amount} = body, conn} when map_size(body) == 1 <- body(conn),
         true <- (is_integer(amount) and amount in 1..@max_amount) || :bad_amount do
      bid = %{user_id: user.id, amount: amount, idempotency_key: key}
      Trace.set(%{"auction.id": auction_id})
      answer(conn, auction_id, Auctions.place_bid(auction_id, bid))
    else
      :rate_limited ->
        too_many(conn)

      :error ->
        error(conn, 404, "not_found", "no such auction")

      {:ok, _not_canonical} ->
        error(conn, 404, "not_found", "no such auction")

      :bad_key ->
        error(conn, 400, "bad_request", "an Idempotency-Key header (1-100 chars) is required")

      _bad_body ->
        error(conn, 400, "bad_request", "amount must be a positive whole number of cents")
    end
  end

  defp answer(conn, auction_id, {:ok, %{id: bid_id}}) do
    bid = read_bid(auction_id, bid_id)
    json(conn, if(bid.status == "pending", do: 202, else: 201), %{bid: bid})
  end

  defp answer(conn, _auction_id, {:error, :not_found}),
    do: error(conn, 404, "not_found", "no such auction")

  defp answer(conn, _auction_id, {:error, :key_reused}) do
    message = "this Idempotency-Key was already used for a different bid"
    error(conn, 422, "idempotency_conflict", message)
  end

  defp answer(conn, _auction_id, {:error, :invalid_bid}),
    do: error(conn, 400, "bad_request", "amount must be a positive whole number of cents")

  defp answer(conn, _auction_id, {:error, _unavailable}), do: unavailable(conn)

  defp read_bid(auction_id, bid_id),
    do: auction_id |> EventStore.load_bid(bid_id) |> PublicView.bid(auction_id, bid_id)

  # Valid UTF-8 without NUL, which is what Postgres text can hold.
  defp idempotency_key(conn) do
    with [key] <- get_req_header(conn, "idempotency-key"),
         true <- String.valid?(key) and not String.contains?(key, <<0>>),
         length when length in 1..@max_key_length <- String.length(key) do
      {:ok, key}
    else
      _ -> :bad_key
    end
  end

  # -- cards and the webhook -------------------------------------------------

  defp card_required?, do: Payments.adapter() == Payments.Stripe

  # Each card call is a Stripe call, so it is rate limited like a bid.
  defp card_route(conn, fun) do
    if card_required?() do
      signed_in(conn, "sign in first", &limited_card(&1, &2, fun))
    else
      not_found(conn)
    end
  end

  defp limited_card(conn, user, fun) do
    if RateLimit.allow?({:card, user.id}, env(:bid_rate_limit)),
      do: fun.(conn, user),
      else: too_many(conn)
  end

  defp finish_card(conn, user, setup_intent_id) do
    case Cards.finish_setup(user.id, setup_intent_id) do
      :ok ->
        json(conn, 200, %{hasCard: true})

      :refused ->
        message = "that card setup did not finish for this account"
        error(conn, 422, "card_not_saved", message)

      {:error, :unavailable} ->
        unavailable(conn)
    end
  end

  # The signature is over the raw bytes, so they are read before any decoding.
  defp webhook(conn, secret) do
    with {:ok, raw, conn} <- read_body(conn, length: @max_webhook_bytes),
         header = conn |> get_req_header("stripe-signature") |> List.first(),
         true <- StripeSignature.valid?(header, raw, secret),
         {:ok, %{"id" => id, "type" => type} = event} when is_binary(id) and is_binary(type) <-
           JSON.decode(raw) do
      if Accounts.record_stripe_event(id, type) == :new, do: hurry(event)
      json(conn, 200, %{received: true})
    else
      _ -> error(conn, 400, "bad_request", "not a signed Stripe event")
    end
  end

  # The webhook only speeds things up (spec §4): it makes sure the auction's server
  # is running, so a bid it was waiting on is asked about, and nudges HoldKeeper.
  defp hurry(%{"data" => %{"object" => %{"metadata" => %{} = metadata}}}) do
    with auction_id when is_binary(auction_id) <- metadata[Payments.Stripe.auction_key()] do
      _ = Auctions.ensure_started(auction_id)
    end

    HoldKeeper.nudge()
  end

  defp hurry(_event), do: :ok

  # -- the page --------------------------------------------------------------

  # When the app's origin is this node, there is no page to send anyone to, and a
  # redirect would come straight back.
  defp to_page(conn) do
    origin = env(:app_origin)

    if this_node?(conn, URI.parse(origin)) do
      not_found(conn)
    else
      query = if conn.query_string == "", do: "", else: "?" <> conn.query_string
      redirect(conn, origin <> conn.request_path <> query)
    end
  end

  # Behind the host's proxy TLS has ended, so a request with no port in its Host
  # shows its scheme's default, whatever the origin's is.
  defp this_node?(conn, %URI{host: host, port: port}) do
    conn.host == host and conn.port in [port, URI.default_port(Atom.to_string(conn.scheme))]
  end

  # -- sign-in ---------------------------------------------------------------

  # The state and the PKCE verifier wait in a cookie for GitHub to send the
  # browser back. `__Host-` stops any other site on the domain from setting it.
  @oauth_cookie "__Host-holdfast_oauth"
  @oauth_seconds 600

  defp github_route(conn, fun) do
    cond do
      not GitHub.configured?() -> not_found(conn)
      not RateLimit.allow?({:auth, client(conn)}, env(:auth_rate_limit)) -> too_many(conn)
      true -> fun.(conn)
    end
  end

  defp start_github(conn) do
    state = random()
    verifier = random()

    conn
    |> put_resp_cookie(@oauth_cookie, state <> "." <> verifier, oauth_cookie_options())
    |> redirect(GitHub.authorize_url(state, verifier, callback_url()))
  end

  defp finish_github(conn) do
    conn = conn |> fetch_cookies() |> fetch_query_params()
    waiting = conn.req_cookies[@oauth_cookie]
    conn = delete_resp_cookie(conn, @oauth_cookie, oauth_cookie_options())

    with [state, verifier] <- String.split(waiting || "", ".", parts: 2),
         %{"state" => returned} when is_binary(returned) <- conn.query_params,
         true <- Plug.Crypto.secure_compare(state, returned) do
      identify(conn, conn.query_params, verifier)
    else
      _ -> error(conn, 400, "bad_request", "that sign-in expired, start again from the page")
    end
  end

  defp identify(conn, %{"code" => code}, verifier) when is_binary(code) do
    case GitHub.identify(code, verifier, callback_url()) do
      {:ok, user} ->
        options = [max_age: Accounts.session_seconds()] ++ cookie_options()

        conn
        |> put_resp_cookie(@cookie, Accounts.github_sign_in(user), options)
        |> redirect("/")

      :refused ->
        error(conn, 400, "bad_request", "GitHub did not accept that sign-in, start again")

      {:error, :unavailable} ->
        unavailable(conn)
    end
  end

  # The visitor said no, or GitHub did: back to the page, signed out.
  defp identify(conn, _no_code, _verifier), do: redirect(conn, "/")

  defp callback_url, do: env(:app_origin) <> "/api/auth/github/callback"

  defp random, do: Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

  defp oauth_cookie_options,
    do: [path: "/", http_only: true, same_site: "Lax", secure: true, max_age: @oauth_seconds]

  defp redirect(conn, to) do
    conn
    |> put_resp_header("location", to)
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(302, "")
  end

  # Whom a per-address limit counts. Behind the host's proxy every connection is
  # the proxy's, so the header it sets is named by configuration, and believed
  # only then.
  defp client(conn) do
    with name when is_binary(name) <- Application.get_env(:holdfast_ex, :client_ip_header),
         [value] <- get_req_header(conn, name) do
      value
    else
      _ -> conn.remote_ip
    end
  end

  defp sign_in(conn, login) do
    if Regex.match?(~r/\A[A-Za-z0-9-]{1,39}\z/, login) do
      token = Accounts.dev_sign_in(login)
      options = [max_age: Accounts.session_seconds()] ++ cookie_options()

      conn
      |> put_resp_cookie(@cookie, token, options)
      |> send_resp(204, "")
    else
      bad_login(conn)
    end
  end

  defp bad_login(conn),
    do: error(conn, 400, "bad_request", "login must be 1-39 of A-Z, a-z, 0-9, -")

  defp cookie_options,
    do: [path: "/", http_only: true, same_site: "Lax", secure: env(:secure_cookies)]

  defp current_user(conn) do
    conn = fetch_cookies(conn)
    {conn, Accounts.user(conn.req_cookies[@cookie])}
  end

  defp signed_in(conn, message, fun) do
    case current_user(conn) do
      {conn, nil} -> error(conn, 401, "unauthenticated", message)
      {conn, user} -> fun.(conn, user)
    end
  end

  # -- plugs and helpers -----------------------------------------------------

  # State changes only from our own origin (spec §9). Compared with the configured
  # origin, never the request's Host.
  defp check_origin(%{method: method} = conn, _opts) when method in ["GET", "HEAD"], do: conn

  defp check_origin(conn, _opts) do
    if conn.request_path == "/api/stripe/webhook" or
         get_req_header(conn, "origin") == [env(:app_origin)] do
      conn
    else
      conn |> error(403, "forbidden", "cross-origin request refused") |> halt()
    end
  end

  # The decoded JSON body, or nil if there isn't a small, valid one.
  defp body(conn) do
    case read_body(conn, length: @max_body_bytes) do
      {:ok, body, conn} ->
        case JSON.decode(body) do
          {:ok, decoded} -> {decoded, conn}
          {:error, _} -> {nil, conn}
        end

      {_too_big_or_broken, _, conn} ->
        {nil, conn}
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode_to_iodata!(body))
  end

  defp error(conn, status, error, message),
    do: json(conn, status, %{error: error, message: message})

  defp not_found(conn), do: error(conn, 404, "not_found", "not found")
  defp too_many(conn), do: error(conn, 429, "rate_limited", "too many requests")
  defp unavailable(conn), do: error(conn, 503, "unavailable", "try again in a moment")

  defp env(key), do: Application.fetch_env!(:holdfast_ex, key)

  @impl Plug.ErrorHandler
  def handle_errors(conn, %{reason: %module{}})
      when module in [DBConnection.ConnectionError, Postgrex.Error],
      do: unavailable(conn)

  def handle_errors(conn, _error),
    do: error(conn, conn.status, "internal", "something went wrong")
end
