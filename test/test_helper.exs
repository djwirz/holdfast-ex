# Opt-in: `:shared_fake` needs Node and the pinned Holdfast, and `:cluster` starts
# a second node (CI runs both). `:stripe_live` needs a test-mode key and is only
# ever run by hand.
ExUnit.start(exclude: [:shared_fake, :stripe_live, :cluster])
