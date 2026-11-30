#!/usr/bin/env bash
# Builds the release image, migrates a throwaway Postgres with it, starts it as
# production would, and runs scripts/smoke.sh against it. Needs Docker.
#
# The keys are placeholders and Stripe's address is pointed at nowhere inside the
# container, so nothing leaves the machine.
set -euo pipefail
cd "$(dirname "$0")/.."

image=holdfast-ex:smoke
network=hfx-smoke
port="${PORT:-8080}"

cleanup() {
  docker rm -f hfx-smoke-app hfx-smoke-db > /dev/null 2>&1 || true
  docker network rm "$network" > /dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup

[ "${BUILD:-1}" = 0 ] || docker build -q -t "$image" . > /dev/null
docker network create "$network" > /dev/null
docker run -d --name hfx-smoke-db --network "$network" \
  -e POSTGRES_PASSWORD=postgres -e POSTGRES_DB=holdfast_ex postgres:18.7 > /dev/null
for _ in $(seq 60); do
  docker exec hfx-smoke-db pg_isready -q -h 127.0.0.1 -U postgres && break
  sleep 0.5
done

settings=(
  --network "$network"
  --add-host api.stripe.com:127.0.0.1
  -e DATABASE_URL=ecto://postgres:postgres@hfx-smoke-db:5432/holdfast_ex
  -e PORT=8080
  -e APP_ORIGIN=https://smoke.localhost
  -e ALIAS_KEY=a-placeholder-for-the-image-smoke-test
  -e STRIPE_SECRET_KEY=sk_test_ci
  -e STRIPE_PUBLISHABLE_KEY=pk_test_ci
  -e GITHUB_CLIENT_ID=ci
  -e GITHUB_CLIENT_SECRET=ci
  -e CLIENT_IP_HEADER=x-real-ip
  -e DEMO_AUCTIONS=1
)

docker run --rm "${settings[@]}" "$image" /app/bin/holdfast_ex eval 'HoldfastEx.Release.migrate()'
docker run -d --name hfx-smoke-app -p "127.0.0.1:$port:8080" "${settings[@]}" "$image" > /dev/null

for _ in $(seq 60); do
  curl -sf -o /dev/null "http://127.0.0.1:$port/healthz" && break
  sleep 0.5
done

status=0
ORIGIN=https://smoke.localhost scripts/smoke.sh "http://127.0.0.1:$port" || status=$?
docker stats --no-stream --format 'memory: app {{.Name}} {{.MemUsage}}' hfx-smoke-app hfx-smoke-db
[ "$status" = 0 ] || docker logs --tail 80 hfx-smoke-app
exit "$status"
