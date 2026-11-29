# Applies ops/alerts.json to a Grafana stack: a folder, an email contact point and
# one rule group. Safe to run again. It changes nothing else on the stack: each
# rule names its contact point, so the stack's notification policy is left alone.
#
#   GRAFANA_URL=https://<stack>.grafana.net GRAFANA_TOKEN=... ALERT_EMAIL=... \
#     mix run --no-start scripts/alerts.exs
#
# --dry-run prints what it would send, and needs none of them.
#
# The token is a service account's with the Editor role. It is read from the
# environment and never printed. These are Grafana's "legacy" provisioning
# routes, deprecated but served; their successors were still beta (ADR 0022).

dry_run? = "--dry-run" in System.argv()

env = fn name, example ->
  case System.get_env(name) do
    value when value not in [nil, ""] -> value
    _ when dry_run? -> example
    _ -> raise "set #{name}"
  end
end

url = env.("GRAFANA_URL", "https://example.grafana.net") |> String.trim_trailing("/")
token = env.("GRAFANA_TOKEN", "none")
email = env.("ALERT_EMAIL", "someone@example.com")

spec = "ops/alerts.json" |> File.read!() |> JSON.decode!()
%{"folder" => folder, "group" => group, "contactPoint" => contact_point} = spec

{:ok, _} = Application.ensure_all_started(:req)

request = fn method, path, body ->
  if dry_run? do
    IO.puts("#{String.upcase(to_string(method))} #{path}")
    if body, do: IO.puts(JSON.encode!(body))
    %{status: 200, body: []}
  else
    options = [
      method: method,
      url: url <> path,
      auth: fn -> {:bearer, token} end,
      # Lets the rules be looked at and silenced in the UI.
      headers: [{"x-disable-provenance", "true"}],
      redirect: false,
      retry: false
    ]

    Req.request!(if body, do: [json: body] ++ options, else: options)
  end
end

ok! = fn response, what, accepted ->
  if response.status not in accepted do
    raise "#{what} failed: #{response.status} #{inspect(response.body)}"
  end

  response
end

# The stack's own metrics database.
datasource =
  if dry_run? do
    "<prometheus-uid>"
  else
    sources = ok!.(request.(:get, "/api/datasources", nil), "listing data sources", [200]).body
    prometheus = Enum.filter(sources, &(&1["type"] == "prometheus"))

    chosen =
      Enum.find(prometheus, &(&1["isDefault"] == true)) ||
        Enum.find(prometheus, &String.ends_with?(&1["name"], "-prom")) ||
        raise "no Prometheus data source found"

    chosen["uid"]
  end

# 409 and 412 mean it is there already.
ok!.(request.(:post, "/api/folders", folder), "creating the folder", [200, 409, 412])

contact = %{
  uid: "hfx-email",
  name: contact_point,
  type: "email",
  settings: %{addresses: email}
}

response = request.(:put, "/api/v1/provisioning/contact-points/#{contact.uid}", contact)

if response.status not in [200, 202] do
  ok!.(
    request.(:post, "/api/v1/provisioning/contact-points", contact),
    "creating the contact point",
    [200, 202]
  )
end

rules =
  for rule <- spec["rules"] do
    %{
      uid: rule["uid"],
      title: rule["title"],
      condition: "B",
      for: rule["for"],
      noDataState: rule["noData"],
      execErrState: "Error",
      folderUID: folder["uid"],
      ruleGroup: group,
      annotations: %{
        summary: rule["summary"],
        runbook_url:
          "https://github.com/djwirz/holdfast-ex/blob/main/docs/runbook.md##{rule["runbook"]}"
      },
      labels: %{service: "holdfast-ex"},
      notification_settings: %{receiver: contact_point},
      data: [
        %{
          refId: "A",
          datasourceUid: datasource,
          relativeTimeRange: %{from: 600, to: 0},
          model: %{refId: "A", expr: rule["expr"], instant: true}
        },
        %{
          refId: "B",
          datasourceUid: "__expr__",
          relativeTimeRange: %{from: 0, to: 0},
          model: %{
            refId: "B",
            type: "threshold",
            expression: "A",
            conditions: [%{evaluator: %{type: "gt", params: [rule["above"]]}}]
          }
        }
      ]
    }
  end

body = %{
  title: group,
  folderUid: folder["uid"],
  interval: spec["intervalSeconds"],
  rules: rules
}

path = "/api/v1/provisioning/folder/#{folder["uid"]}/rule-groups/#{group}"
ok!.(request.(:put, path, body), "writing the rules", [200, 201, 202])
verb = if dry_run?, do: "would be applied", else: "applied"
IO.puts("#{length(rules)} alert rules #{verb}, notifying #{contact_point}")
