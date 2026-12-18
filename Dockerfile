# syntax=docker/dockerfile:1

FROM rust:1-slim-bookworm AS builder
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY src ./src
RUN cargo build --release --bin ashdb

FROM debian:bookworm-slim
LABEL org.opencontainers.image.source="https://github.com/taoyichen/ashdb"
LABEL org.opencontainers.image.description="Zero-dependency, crash-safe embedded KV store in Rust"
LABEL org.opencontainers.image.licenses="MIT"
COPY --from=builder /src/target/release/ashdb /usr/local/bin/ashdb
ENTRYPOINT ["ashdb"]
CMD ["--help"]
