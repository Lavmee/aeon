# The push relay as an image. The crate is part of the workspace, so the context is the
# repository's root: `docker build -f push-relay/Dockerfile .`, or push-relay/compose.yaml.
FROM rust:1.100.1-slim-trixie AS build
WORKDIR /src
COPY . .
# The registry and the build are kept between builds: a change to the relay rebuilds only it.
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target \
    cargo build --release --locked -p aeon-push && cp target/release/aeon-push /aeon-push

FROM debian:trixie-slim
# APNs is reached over HTTPS, checked against the system's trusted roots.
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=build /aeon-push /usr/local/bin/aeon-push
# Not root. Its home, /data, is a volume this user owns: the APNs key, handle.key, revoked.json.
USER 10001:10001
ENV AEON_PUSH_LISTEN=0.0.0.0:8470 AEON_PUSH_HOME=/data
EXPOSE 8470
ENTRYPOINT ["/usr/local/bin/aeon-push"]
