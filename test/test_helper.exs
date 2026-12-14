# Opt-in: `:shared_fake` needs Node and the pinned Holdfast, and `:cluster` starts
# a second node (CI runs both). `:stripe_live` needs a test-mode key and is only
# ever run by hand.
# A busy machine can leave a process waiting seconds for its turn (on a loaded
# Mac a 10 ms sleep has taken a second), so `assert_receive` waits far longer
# than it needs. A passing test doesn't wait at all.
ExUnit.start(
  exclude: [:shared_fake, :stripe_live, :cluster],
  assert_receive_timeout: 10_000
)
