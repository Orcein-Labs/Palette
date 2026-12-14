#!/usr/bin/env bash
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel)"
CARGO_HOME_DIR="${CARGO_HOME:-$HOME/.cargo}"
SEP=$'\x1f'

# Use CARGO_ENCODED_RUSTFLAGS (\x1f-separated) so checkout paths containing
# spaces (e.g. "/path/with spaces/Palette") never split --remap-path-prefix.
flags=(
  "--remap-path-scope=all"
  "--remap-path-prefix=${CARGO_HOME_DIR}=/cargo"
  "--remap-path-prefix=${ROOT}=/palette"
)
if [[ -n "${CARGO_ENCODED_RUSTFLAGS:-}" ]]; then
  IFS="${SEP}" read -r -a existing <<< "${CARGO_ENCODED_RUSTFLAGS}"
  flags+=("${existing[@]}")
elif [[ -n "${RUSTFLAGS:-}" ]]; then
  read -r -a existing <<< "${RUSTFLAGS}"
  flags+=("${existing[@]}")
fi

encoded=""
for f in "${flags[@]}"; do
  [[ -z "${f}" ]] && continue
  if [[ -n "${encoded}" ]]; then
    encoded+="${SEP}${f}"
  else
    encoded="${f}"
  fi
done

unset RUSTFLAGS
export CARGO_ENCODED_RUSTFLAGS="${encoded}"

exec cargo build --release --locked --manifest-path "${ROOT}/runtime/host/Cargo.toml" "$@"
