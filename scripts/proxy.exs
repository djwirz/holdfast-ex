# A round-robin TCP proxy for local two-node runs (spec §10): one port in front of
# several nodes. It passes bytes through as they come, so event streams aren't
# buffered, and a node that refuses a connection is skipped.
#
#   elixir scripts/proxy.exs 3000 3001 3002

defmodule Proxy do
  @options [:binary, packet: :raw, active: false]

  def listen(port, backends) do
    options = @options ++ [reuseaddr: true, ip: {127, 0, 0, 1}, backlog: 1024]
    {:ok, socket} = :gen_tcp.listen(port, options)
    accept(socket, backends, 0)
  end

  # One connection each in turn. A connection stays with its node.
  defp accept(socket, backends, turn) do
    {:ok, client} = :gen_tcp.accept(socket)
    order = Enum.drop(backends, rem(turn, length(backends))) ++ backends

    handler =
      spawn(fn ->
        receive do
          :go -> serve(client, Enum.take(order, length(backends)))
        end
      end)

    :ok = :gen_tcp.controlling_process(client, handler)
    send(handler, :go)
    accept(socket, backends, turn + 1)
  end

  defp serve(client, []), do: :gen_tcp.close(client)

  defp serve(client, [port | others]) do
    case :gen_tcp.connect(~c"127.0.0.1", port, @options, 1_000) do
      {:ok, node} ->
        spawn_link(fn -> pipe(node, client) end)
        pipe(client, node)

      {:error, _down} ->
        serve(client, others)
    end
  end

  # Until either side closes, which closes both.
  defp pipe(from, to) do
    with {:ok, data} <- :gen_tcp.recv(from, 0),
         :ok <- :gen_tcp.send(to, data) do
      pipe(from, to)
    else
      _ ->
        _ = :gen_tcp.shutdown(from, :read_write)
        _ = :gen_tcp.shutdown(to, :read_write)
    end
  end
end

[port | backends] = Enum.map(System.argv(), &String.to_integer/1)
Proxy.listen(port, backends)
