#!/usr/bin/env bash
# Checks from outside that the deployed node's metrics reach Grafana Cloud, which
# the node can't tell (an export Grafana rejects is only a log line). Reads only.
#
#   GRAFANA_URL=https://<stack>.grafana.net GRAFANA_READ_TOKEN=... scripts/metrics-check.sh
#
# Asks the stack's Prometheus data source, through Grafana's API, for series with
# job="holdfast-ex" (the stack is shared with another project, so never without
# it). Fails when the newest sample is older than MAX_AGE_SECONDS (default 300),
# and when the counters and histograms (the kinds that once drew a 400 for delta
# temporality) have no series at all.
set -euo pipefail

url="${GRAFANA_URL:?set GRAFANA_URL}"
url="${url%/}"
token="${GRAFANA_READ_TOKEN:?set GRAFANA_READ_TOKEN}"
max_age="${MAX_AGE_SECONDS:-300}"
failed=0

api() { curl -fsS --max-time 20 --retry 3 --retry-delay 5 -H "authorization: Bearer $token" "$@"; }

uid=$(api "$url/api/datasources" | jq -r '[.[] | select(.type == "prometheus")] | (map(select(.isDefault)) + .)[0].uid // empty')
[ -n "$uid" ] || { echo "FAIL  no Prometheus data source found" >&2; exit 1; }

# query PROMQL: the first value of the first result, or nothing.
query() {
  api -G --data-urlencode "query=$1" "$url/api/datasources/proxy/uid/$uid/api/v1/query" |
    jq -r '.data.result[0].value[1] // empty'
}

# The gauges are read at every export, so a node that exports has a fresh one.
age=$(query 'time() - max(timestamp(holdfast_vm_memory_bytes{job="holdfast-ex"}))')
if [ -z "$age" ]; then
  echo "FAIL  no holdfast_vm_memory_bytes from job holdfast-ex: nothing arrives" >&2
  failed=1
elif [ "${age%.*}" -gt "$max_age" ]; then
  echo "FAIL  newest metric is ${age%.*}s old (limit ${max_age}s)" >&2
  failed=1
else
  echo "ok    metrics are fresh (${age%.*}s)"
fi

# A replay is recorded each time an auction's process starts, so this histogram
# has a series as soon as the node has served any auction.
count=$(query 'count({__name__=~"holdfast_replay_duration_milliseconds.*", job="holdfast-ex"})')
if [ -z "$count" ]; then
  echo "FAIL  no holdfast_replay_duration_milliseconds series: histograms are not accepted" >&2
  failed=1
else
  echo "ok    histograms arrive ($count series)"
fi

exit "$failed"
