defmodule HoldfastEx.Accounts do
  @moduledoc """
  Users and sessions (spec §9). The cookie carries 32 random bytes and the table
  stores only their SHA-256, so a copy of the database signs nobody in. Expiry is
  by database time.
  """

  alias HoldfastEx.Repo

  @session_seconds 7 * 24 * 60 * 60

  @type user :: %{id: String.t(), login: String.t()}

  def session_seconds, do: @session_seconds

  @doc "Signs a dev login in, creating it the first time, and returns the cookie value."
  @spec dev_sign_in(String.t()) :: String.t()
  def dev_sign_in(login) do
    %{rows: [[user_id]]} =
      Repo.query!(
        "INSERT INTO users (login, dev) VALUES ($1, true) " <>
          "ON CONFLICT (login) WHERE dev DO UPDATE SET login = EXCLUDED.login RETURNING id",
        [login]
      )

    new_session(user_id)
  end

  @doc """
  Signs a GitHub user in by GitHub's id, keeping their login current, and returns
  the cookie value.
  """
  @spec github_sign_in(%{id: pos_integer(), login: String.t()}) :: String.t()
  def github_sign_in(%{id: github_id, login: login}) do
    %{rows: [[user_id]]} =
      Repo.query!(
        "INSERT INTO users (login, dev, github_id) VALUES ($1, false, $2) " <>
          "ON CONFLICT (github_id) DO UPDATE SET login = EXCLUDED.login RETURNING id",
        [login, github_id]
      )

    new_session(user_id)
  end

  defp new_session(user_id) do
    token = :crypto.strong_rand_bytes(32)

    %{num_rows: 1} =
      Repo.query!(
        "INSERT INTO sessions (id, user_id, expires_at) " <>
          "VALUES ($1, $2, now() + make_interval(secs => $3))",
        [hash(token), user_id, @session_seconds / 1]
      )

    Base.url_encode64(token, padding: false)
  end

  @spec user(String.t() | nil) :: user() | nil
  def user(cookie) do
    with {:ok, token} <- decode(cookie),
         %{rows: [[id, login]]} <-
           Repo.query!(
             "SELECT u.id, u.login FROM sessions s JOIN users u ON u.id = s.user_id " <>
               "WHERE s.id = $1 AND s.expires_at > now()",
             [hash(token)]
           ) do
      %{id: Ecto.UUID.load!(id), login: login}
    else
      _ -> nil
    end
  end

  @spec sign_out(String.t() | nil) :: :ok
  def sign_out(cookie) do
    case decode(cookie) do
      {:ok, token} ->
        %{} = Repo.query!("DELETE FROM sessions WHERE id = $1", [hash(token)])
        :ok

      :error ->
        :ok
    end
  end

  # -- Stripe ids ------------------------------------------------------------

  @doc "Remembers a webhook event's id, and says whether it is the first time."
  @spec record_stripe_event(String.t(), String.t()) :: :new | :seen
  def record_stripe_event(id, type) do
    case Repo.query!(
           "INSERT INTO stripe_events (id, type) VALUES ($1, $2) ON CONFLICT (id) DO NOTHING",
           [id, type]
         ) do
      %{num_rows: 1} -> :new
      %{num_rows: 0} -> :seen
    end
  end

  @doc "The Customer and card a bid is authorized with, or nil without one."
  @spec saved_card(String.t()) ::
          %{customer_id: String.t(), payment_method_id: String.t()} | nil
  def saved_card(user_id) do
    case stripe_ids(user_id) do
      [customer, card] when is_binary(customer) and is_binary(card) ->
        %{customer_id: customer, payment_method_id: card}

      _ ->
        nil
    end
  end

  @spec customer_id(String.t()) :: String.t() | nil
  def customer_id(user_id) do
    case stripe_ids(user_id) do
      [customer, _card] -> customer
      nil -> nil
    end
  end

  @spec put_customer_id(String.t(), String.t()) :: :ok
  def put_customer_id(user_id, customer),
    do: update_user("stripe_customer_id", user_id, customer)

  @spec put_payment_method_id(String.t(), String.t()) :: :ok
  def put_payment_method_id(user_id, payment_method),
    do: update_user("default_payment_method_id", user_id, payment_method)

  defp stripe_ids(user_id) do
    with {:ok, id} <- Ecto.UUID.dump(user_id),
         %{rows: [row]} <-
           Repo.query!(
             "SELECT stripe_customer_id, default_payment_method_id FROM users WHERE id = $1",
             [id]
           ) do
      row
    else
      _ -> nil
    end
  end

  # `column` is one of ours, never input.
  defp update_user(column, user_id, value) do
    %{num_rows: 1} =
      Repo.query!("UPDATE users SET #{column} = $2 WHERE id = $1", [
        Ecto.UUID.dump!(user_id),
        value
      ])

    :ok
  end

  defp decode(cookie) when is_binary(cookie), do: Base.url_decode64(cookie, padding: false)
  defp decode(nil), do: :error

  defp hash(token), do: :crypto.hash(:sha256, token)
end
