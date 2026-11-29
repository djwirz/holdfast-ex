defmodule HoldfastEx.Holds do
  @moduledoc """
  Which holds should exist, as pure functions of an auction's state (ADRs 0006,
  0017). `HoldfastEx.HoldKeeper` acts on the answers.

  Once a hold is unwanted it stays unwanted: a bid only moves from pending to an
  outcome, and from current high to outbid. So holds listed at the provider
  *before* the log is read can safely be judged against it.
  """

  alias HoldfastEx.Auction.State

  @typedoc "A live hold at the provider, as far as judging it needs."
  @type hold :: %{
          :id => String.t(),
          :bid_id => String.t(),
          optional(atom()) => term()
        }

  @doc "The holds to cancel, of this auction's live ones."
  @spec unwanted(State.t(), [hold]) :: [hold] when hold: hold()
  def unwanted(%State{} = state, holds), do: Enum.reject(holds, &wanted?(state, &1))

  defp wanted?(state, %{id: intent, bid_id: bid_id}) do
    case state.bids[bid_id] do
      # The intent is written before the provider is called (ADR 0006), so a bid
      # the log doesn't have was never ours to hold.
      nil ->
        false

      # In flight: its hold may be the one the decision is about to need.
      %{status: :pending} ->
        true

      # From here the log names the bid's hold, and any other is a second one.
      %{status: :authorized, payment_intent_id: ^intent} ->
        true

      %{status: :accepted, payment_intent_id: ^intent} ->
        state.current_high.bid_id == bid_id and state.capture != :succeeded

      _resolved_or_second ->
        false
    end
  end

  @doc "The winner's hold still to be captured, or nil."
  @spec capture_due(State.t()) :: %{payment_intent_id: String.t(), amount: pos_integer()} | nil
  def capture_due(%State{closed: %{winner_bid_id: winner}, capture: capture} = state)
      when is_binary(winner) and capture != :succeeded do
    bid = state.bids[winner]
    %{payment_intent_id: bid.payment_intent_id, amount: bid.amount}
  end

  def capture_due(%State{}), do: nil
end
