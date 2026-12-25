#!/usr/bin/env bash
# Origin: wanda
# Packs a bridge that runs by itself: its compiled code, the pinned Erlang/OTP and Elixir, the core
# and the guest executor.
#   release.sh OUT ERL ELIXIR CORE EXECUTOR LIB.ex...
set -euo pipefail

out="$(realpath -m "$1")"
erl_bin="$(cd "$(dirname "$2")" && pwd)"
elixir_bin="$(cd "$(dirname "$3")" && pwd)"
core="$4"
executor="$5"
shift 5

stage="$(mktemp -d)"
trap 'rm -rf -- "$stage"' EXIT
mkdir -p "$stage/bin" "$stage/ebin" "$stage/core" "$stage/guest" "$stage/home"

HOME="$stage/home" LANG=C.UTF-8 PATH="$erl_bin:$elixir_bin:/usr/bin:/bin" \
  elixirc --warnings-as-errors -o "$stage/ebin" "$@"

cp -RL "$(dirname "$erl_bin")" "$stage/otp"
cp -RL "$(dirname "$elixir_bin")" "$stage/elixir"
cp -L "$core" "$stage/core/wanda_core"
cp -L "$executor" "$stage/guest/wanda-executor"
rmdir "$stage/home"

cat >"$stage/bin/wanda-bridge" <<'LAUNCHER'
#!/bin/sh
# Starts the bridge from where it was unpacked. Settings come from the environment
# (Wanda.Bridge.Main). Run `otp/Install -minimal <this folder>/otp` once after unpacking.
here="$(dirname "$(dirname "$(readlink -f "$0")")")"
export WANDA_BRIDGE_CORE="$here/core/wanda_core"
export WANDA_BRIDGE_EXECUTOR="$here/guest/wanda-executor"
export PATH="$here/otp/bin:$here/elixir/bin:/usr/bin:/bin"
export LANG=C.UTF-8
export HOME="${HOME:-/nonexistent}"
exec "$here/elixir/bin/elixir" --erl "-noinput" -pa "$here/ebin" -e "Wanda.Bridge.Main.run()"
LAUNCHER
chmod 0755 "$stage/bin/wanda-bridge"

tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -C "$stage" -czf "$out" .
