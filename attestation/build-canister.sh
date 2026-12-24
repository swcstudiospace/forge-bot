#!/usr/bin/env bash
# Origin: wanda
# Builds ./forge-attestation.wasm and prints its sha256.
set -euo pipefail
cd "$(dirname "$0")"
# A clean environment keeps RUSTFLAGS, wrappers and the like out of the wasm.
env -i \
  HOME="$HOME" \
  PATH="$PATH" \
  CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" \
  RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}" \
  CARGO_TARGET_DIR="$PWD/target" \
  cargo build --locked --release --target wasm32-unknown-unknown -p forge-attestation-canister
install -m 0644 target/wasm32-unknown-unknown/release/forge_attestation_canister.wasm ./forge-attestation.wasm
sha256sum ./forge-attestation.wasm
