# Build the release NIF on Bookworm to avoid a glibc 2.39 dependency.
FROM rust:1.101.0-slim-bookworm@sha256:caa025454039d15b7ee1b7b546feda744fd691614fb9a9299c92b33459e0d7de AS rust
FROM hexpm/elixir:1.20.5-erlang-29.2-debian-bookworm-20261218@sha256:bd1b5148ad2d59acb23ec591357dca36e6061133081decba9ef7c24a8a556c21
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential ca-certificates curl xz-utils zlib1g-dev procps \
    && rm -rf /var/lib/apt/lists/*
COPY install-tools.sh /tmp/install-tools.sh
RUN bash /tmp/install-tools.sh /opt/compat
ENV PATH="/opt/compat/bin:${PATH}"
ARG ERL_FLAGS=""
RUN mix local.hex 2.8.0 --force
COPY --from=rust /usr/local/cargo /usr/local/cargo
COPY --from=rust /usr/local/rustup /usr/local/rustup
ENV RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo PATH="/usr/local/cargo/bin:${PATH}"
WORKDIR /work
