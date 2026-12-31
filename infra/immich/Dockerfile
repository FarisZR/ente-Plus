# syntax=docker/dockerfile:1
FROM rust:1.101-bookworm AS build
RUN apt-get update && apt-get install -y --no-install-recommends libdbus-1-dev libssl-dev pkg-config && rm -rf /var/lib/apt/lists/*
WORKDIR /src/rust
COPY rust/ ./
ENV CARGO_NET_GIT_FETCH_WITH_CLI=true
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/usr/local/cargo/git \
    --mount=type=cache,target=/src/rust/target \
    cargo build --locked --release --jobs 6 --features immich --package ente-cli && \
    install -s target/release/ente /usr/local/bin/ente

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates python3 postgresql-client libdbus-1-3 libssl3 && rm -rf /var/lib/apt/lists/* && \
    install -d -m 0700 /state /library
COPY --from=build /usr/local/bin/ente /usr/local/bin/ente
COPY infra/immich/worker.py /usr/local/bin/worker.py
RUN python3 -c "import json, secrets, urllib.request" && ente photos immich --help > /dev/null
ENV ENTE_CLI_HOME=/state/cli PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
ENTRYPOINT ["python3", "/usr/local/bin/worker.py"]
CMD ["run"]
