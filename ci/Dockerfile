FROM hexpm/elixir:1.20.5-erlang-29.2-debian-trixie-20261218@sha256:4b683498323c4e18b31631b6c25e6dc52de4b4571150f8599417dc5f313b1c64
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential ca-certificates curl xz-utils zlib1g-dev procps \
    && rm -rf /var/lib/apt/lists/*
COPY install-tools.sh /tmp/install-tools.sh
RUN bash /tmp/install-tools.sh /opt/compat
ENV PATH="/opt/compat/bin:${PATH}"
ARG ERL_FLAGS=""
RUN mix local.hex 2.8.0 --force
WORKDIR /work
