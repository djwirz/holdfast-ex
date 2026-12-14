defmodule HoldfastEx.StripeLiveTest do
  @moduledoc """
  The adapter and card setup against Stripe's real test mode (spec §10). Opt-in,
  by hand before a payment-touching merge, never in CI:

      scripts/stripe-live.sh

  It creates test customers and holds in the account the key belongs to, and
  cancels the holds it leaves. It stands in for Stripe's card form with Stripe's
  published test payment methods.
  """

  use HoldfastEx.Test.DBCase, async: false

  alias HoldfastEx.Accounts
  alias HoldfastEx.Cards
  alias HoldfastEx.HoldKeeper
  alias HoldfastEx.Invariants
  alias HoldfastEx.Payments.Stripe
  alias HoldfastEx.Payments.Stripe.Client

  @moduletag :stripe_live
  @moduletag :capture_log
  @moduletag timeout: 120_000

  setup do
    key = System.get_env("STRIPE_SECRET_KEY")

    unless is_binary(key) and String.starts_with?(key, "sk_test_"),
      do: flunk("set STRIPE_SECRET_KEY to a test-mode key (sk_test_...): scripts/stripe-live.sh")

    previous = Application.fetch_env!(:holdfast_ex, :stripe_secret_key)
    Application.put_env(:holdfast_ex, :stripe_secret_key, key)
    on_exit(fn -> Application.put_env(:holdfast_ex, :stripe_secret_key, previous) end)
    # Whatever is still held when a test ends is released.
    on_exit(&release_everything/0)
  end

  # Only holds of auctions in this test database.
  defp release_everything do
    %{rows: rows} = HoldfastEx.Repo.query!("SELECT DISTINCT auction_id FROM auction_events")
    ours = MapSet.new(rows, fn [id] -> Ecto.UUID.load!(id) end)
    {:ok, holds} = Stripe.list_holds()

    for hold <- holds,
        hold.auction_id in ours or String.starts_with?(hold.auction_id, "live-"),
        do: Stripe.cancel(hold.id)
  end

  defp user(login) do
    _ = Accounts.dev_sign_in(login)
    %{rows: [[id]]} = HoldfastEx.Repo.query!("SELECT id FROM users WHERE login = $1", [login])
    Ecto.UUID.load!(id)
  end

  defp post!(path, form) do
    assert {:ok, %{status: 200, body: body}} = Client.request(:card, :post, path, form: form)
    body
  end

  # A user with a card saved the way the page does it: our SetupIntent, confirmed
  # (here by API, in the browser by Stripe's form), then checked by us.
  defp user_with_card(login) do
    id = user(login)
    assert {:ok, secret} = Cards.start_setup(id)
    [setup_intent, _] = String.split(secret, "_secret_")
    assert Cards.finish_setup(id, setup_intent) == :refused

    post!("/setup_intents/#{setup_intent}/confirm", [{"payment_method", "pm_card_visa"}])
    assert Cards.finish_setup(id, setup_intent) == :ok
    id
  end

  # A customer holding one of Stripe's test cards that refuse later charges.
  defp card(payment_method) do
    customer = post!("/customers", [{"description", "holdfast-ex live suite"}])["id"]

    attached =
      post!("/payment_methods/#{payment_method}/attach", [{"customer", customer}])["id"]

    %{customer_id: customer, payment_method_id: attached}
  end

  defp request(user_id, amount \\ 1_500) do
    %{
      auction_id: "live-#{System.unique_integer([:positive])}",
      bid_id: Ecto.UUID.generate(),
      user_id: user_id,
      amount: amount,
      placed_at: DateTime.utc_now()
    }
  end

  test "hold, replay, list, cancel and capture" do
    user_id = user_with_card("live-ann")
    first = request(user_id)

    assert {:ok, held, 1_500} = Stripe.authorize(first)
    assert Stripe.authorize(first) == {:ok, held, 1_500}
    assert {:ok, holds} = Stripe.list_holds()
    assert %{id: held, bid_id: first.bid_id, auction_id: first.auction_id} in holds

    assert Stripe.cancel(held) == :ok
    # Already there: the wrong-state answer counts as success.
    assert Stripe.cancel(held) == :ok
    assert Stripe.capture(held, 1_500) == {:error, "canceled"}

    assert {:ok, winner, 1_500} = Stripe.authorize(request(user_id))
    assert Stripe.capture(winner, 1_500) == :ok
    assert Stripe.capture(winner, 1_500) == :ok
    assert Stripe.cancel(winner) == {:error, "succeeded"}
  end

  test "an old bid's hold is found by its metadata" do
    user_id = user_with_card("live-old")
    placed = request(user_id)
    assert {:ok, held, _} = Stripe.authorize(placed)

    # Pretend a day has passed: it must be looked up, not created.
    old = %{placed | placed_at: DateTime.add(placed.placed_at, -24 * 60 * 60, :second)}
    assert Stripe.authorize(old) == {:ok, held, 1_500}
    assert Stripe.cancel(held) == :ok
  end

  test "a declined card, one that needs authentication, and a tiny amount" do
    Application.put_env(:holdfast_ex, :stripe_card_for, fn
      "declines" -> card("pm_card_chargeCustomerFail")
      "authenticates" -> card("pm_card_authenticationRequired")
      "fine" -> card("pm_card_visa")
    end)

    on_exit(fn -> Application.delete_env(:holdfast_ex, :stripe_card_for) end)

    assert {:error, reason} = Stripe.authorize(request("declines"))
    assert is_binary(reason)
    assert Stripe.authorize(request("authenticates")) == {:error, :authentication_required}
    assert Stripe.authorize(request("fine", 10)) == {:error, "amount_too_small"}
  end

  test "no saved card, no hold" do
    assert Stripe.authorize(request(user("live-cardless"))) == {:error, "no_payment_method"}
  end

  test "an auction on real test mode ends with only the winner's hold, captured" do
    ann = user_with_card("live-first")
    bob = user_with_card("live-second")
    auction = open_auction(15_000, payments: Stripe)

    {:ok, first} = Auctions.place_bid(auction, offer(ann, 500), deadline_ms: 10_000)
    {:ok, second} = Auctions.place_bid(auction, offer(bob, 600), deadline_ms: 10_000)
    assert {first.status, second.status} == {:accepted, :accepted}

    HoldKeeper.run(Stripe)
    eventually(fn -> count(auction, Event.AuctionClosed) == 1 end, 30_000)
    HoldKeeper.run(Stripe)

    assert count(auction, Event.CaptureSucceeded) == 1
    assert count(auction, Event.HoldReleased) == 1
    {:ok, holds} = Stripe.list_holds()
    live = for %{auction_id: ^auction, id: id} <- holds, do: id
    assert Invariants.no_orphaned_holds(EventStore.load(auction), live) == []
    assert_consistent(auction)
  end
end
