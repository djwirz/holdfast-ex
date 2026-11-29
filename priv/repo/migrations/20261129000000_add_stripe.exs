defmodule HoldfastEx.Repo.Migrations.AddStripe do
  use Ecto.Migration

  def change do
    # The bidder's Stripe Customer and saved card (spec §5). Stripe's ids only:
    # no card data ever reaches the server.
    alter table(:users) do
      add :stripe_customer_id, :text
      add :default_payment_method_id, :text
    end

    # Webhook events already seen, so a redelivery does nothing.
    create table(:stripe_events, primary_key: false) do
      add :id, :text, primary_key: true
      add :type, :text, null: false
      add :received_at, :timestamptz, null: false, default: fragment("now()")
    end
  end
end
