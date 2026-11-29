# Does something to a running local cluster, from a hidden node that takes no part
# in it (scripts/storm.sh). Run as:
#
#   elixir --hidden --name probe@127.0.0.1 --cookie C scripts/chaos.exs COMMAND NODE NODE [AUCTION]
#
#   owner A B AUCTION   prints the node running the auction's server
#   split A B           cuts the two apart: neither can reconnect
#   heal A B COOKIE     lets them find each other again

[command, a, b | rest] = System.argv()
[a, b] = Enum.map([a, b], &String.to_atom/1)
true = Node.connect(a)
true = Node.connect(b)

set_cookies = fn for_a, for_b ->
  true = :erpc.call(a, :erlang, :set_cookie, [b, for_a])
  true = :erpc.call(b, :erlang, :set_cookie, [a, for_b])
end

case {command, rest} do
  {"owner", [auction]} ->
    pid = :erpc.call(a, HoldfastEx.Auctions, :whereis, [auction])
    IO.puts(if pid, do: node(pid), else: "none")

  {"split", []} ->
    set_cookies.(:wrong, :also_wrong)
    true = :erpc.call(a, :erlang, :disconnect_node, [b])

  {"heal", [cookie]} ->
    set_cookies.(String.to_atom(cookie), String.to_atom(cookie))
end
