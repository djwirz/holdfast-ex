defmodule HoldfastEx.Test.Spans do
  @moduledoc "Takes finished spans into the test's mailbox, and reads them."

  require Record

  @fields Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl")
  Record.defrecordp(:span, @fields)

  @doc "This process gets every span that ends from now on, on this node."
  def collect do
    :ok = :otel_simple_processor.set_exporter(:otel_exporter_pid, self())
  end

  @doc "Every span until none has ended for `quiet_ms`."
  def drain(quiet_ms \\ 300) do
    receive do
      {:span, record} -> [read(record) | drain(quiet_ms)]
    after
      quiet_ms -> []
    end
  end

  defp read(record) do
    span(
      name: name,
      trace_id: trace,
      span_id: id,
      parent_span_id: parent,
      attributes: attributes
    ) = record

    %{
      name: name,
      trace: trace,
      id: id,
      parent: parent,
      attributes: :otel_attributes.map(attributes)
    }
  end

  @doc "For another node: a bid placed under this context, as if the request came in there."
  def bid_in(context, auction_id, offer),
    do:
      HoldfastEx.Trace.with_context(context, fn ->
        HoldfastEx.Auctions.place_bid(auction_id, offer)
      end)

  @doc "The one span of that name."
  def one(spans, name) do
    [span] = Enum.filter(spans, &(&1.name == name))
    span
  end

  @doc "The names from a span up to its root."
  def path(spans, span) do
    case Enum.find(spans, &(&1.id == span.parent)) do
      nil -> [span.name]
      parent -> [span.name | path(spans, parent)]
    end
  end
end
