# The release image. Versions match .tool-versions; bump them together.

FROM hexpm/elixir:1.20.5-erlang-29.1.3-debian-trixie-20261123-slim AS build
RUN apt-get update && apt-get install -y --no-install-recommends build-essential git ca-certificates
WORKDIR /app
ENV MIX_ENV=prod
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock ./
COPY config/config.exs config/
RUN mix deps.get --only prod --check-locked && mix deps.compile
COPY lib lib
COPY priv/repo priv/repo
COPY config/runtime.exs config/
RUN mix compile --warnings-as-errors && mix release

FROM debian:trixie-20261123-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends libstdc++6 libncurses6 openssl ca-certificates \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=build /app/_build/prod/rel/holdfast_ex ./
# One node, so no distribution. Idle schedulers sleep instead of spinning, since
# the host bills CPU time.
ENV LANG=C.UTF-8 \
    RELEASE_DISTRIBUTION=none \
    RELEASE_TMP=/tmp \
    ERL_FLAGS="+sbwt none +sbwtdcpu none +sbwtdio none"
USER nobody
CMD ["/app/bin/holdfast_ex", "start"]
