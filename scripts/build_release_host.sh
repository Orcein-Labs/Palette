#!/usr/bin/env bash
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel)"
CARGO_HOME_DIR="${CARGO_HOME:-$HOME/.cargo}"
export RUSTFLAGS="--remap-path-scope=all --remap-path-prefix=${CARGO_HOME_DIR}=/cargo --remap-path-prefix=${ROOT}=/palette ${RUSTFLAGS:-}"

exec cargo build --release --locked --manifest-path "${ROOT}/runtime/host/Cargo.toml" "$@"
