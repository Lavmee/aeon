#!/bin/sh
# Checks on a Mac that the workspace builds for Linux, in the push relay's build image
# (push-relay/Dockerfile), so that code under `cfg(target_os = "linux")` (the daemon on a server:
# `idle_time`, systemd) is compiled before CI or the server sees it.
#
# The sources are mounted read-only. The registry and the build are the Docker volumes
# `aeon-cargo-registry` and `aeon-linux-target`: a second run is quick and leaves the Mac's
# `target/` alone. Extra arguments go to `cargo check`.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
image=$(sed -n 's/^FROM \(rust:[^ ]*\) AS build$/\1/p' "$root/push-relay/Dockerfile")
if [ -z "$image" ]; then
    echo "check-linux: push-relay/Dockerfile has no line \"FROM rust:... AS build\"" >&2
    exit 1
fi

# The image's own Rust ($RUST_VERSION there) is the version rust-toolchain.toml pins, but the
# file also asks for rustfmt and clippy, which rustup would download on every run.
exec docker run --rm \
    -v "$root":/src:ro \
    -w /src \
    -v aeon-cargo-registry:/usr/local/cargo/registry \
    -v aeon-linux-target:/target \
    -e CARGO_TARGET_DIR=/target \
    "$image" \
    sh -c 'RUSTUP_TOOLCHAIN="$RUST_VERSION" exec cargo check --workspace --all-targets --locked "$@"' sh "$@"
