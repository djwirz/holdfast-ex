import { defineRailway, github, postgres, project, service, volume } from "railway/iac";

// The Railway project's settings, as code (decisions-log Q55). Service variables
// and secrets are not managed here: they stay in Railway (docs/deploy.md).
export default defineRailway(() => {
  const Postgres = postgres("Postgres", { region: "us-west2" });
  Postgres.deploy = { multiRegionConfig: { "us-west2": { numReplicas: 1 } } };
  Postgres.networking = { privateNetworkEndpoint: "postgres" };
  const postgresVolume = volume("postgres-volume", { alerts: { usage: { "100": {}, "80": {}, "95": {} } }, allowOnlineResize: true, region: "us-west2", sizeMB: 5000 });
  const holdfastEx = service("holdfast-ex", {
    // Deploys follow main, and wait for its CI checks to pass.
    source: github("djwirz/holdfast-ex", { branch: "main", checkSuites: true, upstreamUrl: "https://github.com/djwirz/holdfast-ex" }),
    build: { buildEnvironment: "V3", builder: "DOCKERFILE", dockerfilePath: "Dockerfile" },
    // Migrations run before each deploy; a failure stops it (ADR 0005).
    preDeploy: '/app/bin/holdfast_ex eval "HoldfastEx.Release.migrate()"',
    healthcheck: "/healthz",
    replicas: { "us-west2": 1 },
  });

  return project("welcoming-growth", {
    variables: { managed: false },
    resources: [Postgres, holdfastEx, postgresVolume],
  });
});
