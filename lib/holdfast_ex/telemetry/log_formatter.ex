defmodule HoldfastEx.LogFormatter do
  @moduledoc """
  One JSON object a line, for the host's log search (spec §8). A `:logger`
  formatter with Elixir's own `JSON`.

  Only the metadata named here is written, so whatever else a process or a library
  puts there stays out.
  """

  @metadata [:request_id, :auction_id, :bid_id, :seq, :payment_intent_id] ++
              [:otel_trace_id, :otel_span_id]
  @max_message_bytes 8_000

  @doc false
  def format(%{level: level, msg: msg, meta: meta}, _config) do
    fields =
      for key <- @metadata, value = meta[key], into: %{} do
        {key, plain(value)}
      end

    line =
      Map.merge(fields, %{
        time: time(meta),
        level: level,
        message: message(msg, meta)
      })

    [JSON.encode_to_iodata!(line), ?\n]
  rescue
    # A formatter that raises gets its handler removed.
    _ -> [JSON.encode_to_iodata!(%{level: :error, message: "unformattable log event"}), ?\n]
  end

  defp time(%{time: microseconds}),
    do: microseconds |> DateTime.from_unix!(:microsecond) |> DateTime.to_iso8601()

  defp time(_meta), do: DateTime.to_iso8601(DateTime.utc_now())

  defp message(msg, meta) do
    text = msg |> text(meta) |> IO.chardata_to_string()

    if byte_size(text) > @max_message_bytes,
      do: printable(binary_part(text, 0, @max_message_bytes)) <> " (cut)",
      else: printable(text)
  end

  defp text({:string, chardata}, _meta), do: chardata

  defp text({:report, report}, %{report_cb: callback}) when is_function(callback, 1) do
    {format, args} = callback.(report)
    :io_lib.format(format, args)
  end

  defp text({:report, report}, %{report_cb: callback}) when is_function(callback, 2),
    do: callback.(report, %{depth: 30, chars_limit: @max_message_bytes, single_line: true})

  defp text({:report, report}, _meta), do: inspect(report)
  defp text({format, args}, _meta), do: :io_lib.format(format, args)

  # JSON takes only valid UTF-8, and a cut can fall inside a character.
  defp printable(text), do: if(String.valid?(text), do: text, else: String.replace_invalid(text))

  defp plain(value) when is_binary(value) or is_integer(value), do: value
  # OpenTelemetry's ids are charlists in some versions.
  defp plain(value) when is_list(value), do: IO.chardata_to_string(value)
  defp plain(value), do: inspect(value)
end
