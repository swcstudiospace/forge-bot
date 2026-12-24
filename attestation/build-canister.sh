#!/usr/bin/env bash
# Build the attestation canister wasm. Run from the attestation/ directory.
set -euo pipefail
# F-48: never source an arbitrary host env file (/data/dev/env.sh was a
# supply-chain vector in CI/prod builds). Callers export vars explicitly.
# F-22: never honor an attacker-controlled CARGO_TARGET_DIR (could point
# at a pre-planted tree / symlink redirecting the deployed wasm); always
# build into the in-tree target dir and refuse symlinked artifacts.
cd "$(dirname "$0")"
if [ -n "${CARGO_TARGET_DIR:-}" ]; then
  echo "build-canister.sh: CARGO_TARGET_DIR from the environment is refused; using in-tree target/" >&2
fi
CARGO_TARGET_DIR="$PWD/target"
export CARGO_TARGET_DIR
if [ -L "$CARGO_TARGET_DIR" ]; then
  echo "build-canister.sh: target dir is a symlink; refusing to build" >&2
  exit 1
fi
cargo build --locked --target wasm32-unknown-unknown --release -p forge-attestation-canister
WASM_SRC="$CARGO_TARGET_DIR/wasm32-unknown-unknown/release/forge_attestation_canister.wasm"
if [ -L "$WASM_SRC" ]; then
  echo "build-canister.sh: wasm artifact is a symlink; refusing to deploy it" >&2
  exit 1
fi
cp -- "$WASM_SRC" ./forge-attestation.wasm
# Record the deployed artifact digest so deploys can pin/verify it.
if command -v sha256sum >/dev/null 2>&1; then
  sha256sum ./forge-attestation.wasm
fi
ls -la ./forge-attestation.wasm
