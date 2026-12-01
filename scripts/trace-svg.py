#!/usr/bin/env python3
"""Draws docs/img/trace.svg from one trace's span data as Tempo returns it.

  scripts/trace-svg.py trace.json > docs/img/trace.svg

trace.json is Tempo's trace-by-ID response (JSON). Spans are drawn as a waterfall,
coloured by the node (service.instance.id) each ran on.
"""
import json
import sys

data = json.load(open(sys.argv[1]))
spans = {}
for batch in data["batches"]:
    node = next(a["value"]["stringValue"] for a in batch["resource"]["attributes"] if a["key"] == "service.instance.id")
    for scope in batch["scopeSpans"]:
        for s in scope["spans"]:
            spans[s["spanId"]] = dict(s, node=node.split("@")[0])

t0 = min(int(s["startTimeUnixNano"]) for s in spans.values())
t1 = max(int(s["endTimeUnixNano"]) for s in spans.values())
total = (t1 - t0) / 1e6


def depth(s):
    return 0 if not s.get("parentSpanId") or s["parentSpanId"] not in spans else 1 + depth(spans[s["parentSpanId"]])


rows = sorted(spans.values(), key=lambda s: int(s["startTimeUnixNano"]))
nodes = sorted({s["node"] for s in rows})
colors = dict(zip(nodes, ["#2a6fdb", "#d9730d", "#2e8b57"]))
root = rows[0]["node"]

W, left, right, top, rh = 900, 250, 40, 112, 30
H = top + len(rows) * rh + 60
sc = (W - left - right) / total
trace_id = data["batches"][0]["scopeSpans"][0]["spans"][0]["traceId"]
if len(trace_id) != 32:  # Tempo may return it base64-encoded
    import base64
    trace_id = base64.b64decode(trace_id).hex()

o = [
    f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" role="img" aria-label="One bid\'s trace across {len(nodes)} nodes, {total:.0f} milliseconds in all.">',
    '<style>text{font-family:ui-sans-serif,system-ui,-apple-system,"Segoe UI",sans-serif;fill:#1f2328}.m{fill:#59636e}.w{fill:#fff}.g{stroke:#d1d9e0;stroke-width:1}</style>',
    f'<rect width="{W}" height="{H}" rx="8" fill="#ffffff" stroke="#d1d9e0"/>',
    '<text x="24" y="34" font-size="18" font-weight="600">One bid, traced across two nodes</text>',
    f'<text x="24" y="54" font-size="12.5" class="m">Trace {trace_id[:8]}… in Grafana Tempo, from a local two-node run. The request reaches {root}; the rest runs on the other node.</text>',
]
x0 = 24
for n in nodes:
    o.append(f'<rect x="{x0}" y="66" width="12" height="12" rx="2" fill="{colors[n]}"/><text x="{x0 + 18}" y="76" font-size="12">{n}{", took the request" if n == root else ", owns the auction"}</text>')
    x0 += 190
for ms in range(0, int(total) + 1, 100):
    x = left + ms * sc
    o.append(f'<line class="g" x1="{x:.1f}" y1="{top - 8}" x2="{x:.1f}" y2="{top + len(rows) * rh}"/><text x="{x:.1f}" y="{top - 14}" font-size="11" class="m" text-anchor="middle">{ms} ms</text>')

for i, s in enumerate(rows):
    y = top + i * rh
    off = (int(s["startTimeUnixNano"]) - t0) / 1e6
    dur = (int(s["endTimeUnixNano"]) - int(s["startTimeUnixNano"])) / 1e6
    x, w = left + off * sc, max(dur * sc, 2.5)
    name = s["name"].replace("&", "&amp;")
    o.append(f'<text x="{24 + depth(s) * 14}" y="{y + 17}" font-size="12.5">{name}</text>')
    o.append(f'<rect x="{x:.1f}" y="{y + 5}" width="{w:.1f}" height="16" rx="2" fill="{colors[s["node"]]}"/>')
    text = f"{dur:.1f} ms" if dur >= 1 else f"{dur:.1f} ms"
    if w > 120:
        o.append(f'<text x="{x + 8:.1f}" y="{y + 17}" font-size="11.5" class="w">{text}</text>')
    elif x + w + 6 + len(text) * 6.2 < W - 10:
        o.append(f'<text x="{x + w + 6:.1f}" y="{y + 17}" font-size="11.5" class="m">{text}</text>')
    else:
        o.append(f'<text x="{x - 6:.1f}" y="{y + 17}" font-size="11.5" class="m" text-anchor="end">{text}</text>')

o.append(f'<text x="24" y="{H - 22}" font-size="11.5" class="m">Drawn from the span data Tempo returned: names, start offsets, durations and the node each span ran on.</text>')
o.append("</svg>")
print("\n".join(o))
