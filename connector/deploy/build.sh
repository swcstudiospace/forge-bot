#!/usr/bin/env bash
# Origin: wanda
# Builds what deploy/install.sh installs, as your own user (never with sudo).
#   toolchain/fetch-rattle.sh && toolchain/use-rattle.sh /path/to/rattle   # once
#   connector/deploy/build.sh ~/wanda-connector-dist
set -euo pipefail

out="${1:?usage: connector/deploy/build.sh OUTPUT_DIR}"
[[ $(id -u) -ne 0 ]] || {
  echo "run this as yourself, not with sudo" >&2; exit 1
}
connector="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
mkdir -p "$out"
# With links followed, so that a link cannot lead the output into the repository.
out="$(cd "$out" && pwd -P)"
case "$out/" in
"${connector%/connector}"/*) echo "put the output outside the repository" >&2 && exit 1 ;;
esac

(cd "${connector%/connector}" && bazel build //connector:release)
install -m 0644 "${connector%/connector}/bazel-bin/connector/wanda-bridge.tar.gz" "$out/wanda-bridge.tar.gz"

rm -rf -- "$out/app"
mkdir -p "$out/app"
cp -R "$connector/src" "$connector/bin" "$connector/package.json" "$connector/package-lock.json" "$out/app/"
(cd "$out/app" && npm ci --omit=dev --ignore-scripts --no-fund)

rm -rf -- "$out/deploy"
cp -R "$connector/deploy" "$out/deploy"
git -C "$connector" rev-parse HEAD >"$out/commit"
# The checkout and its git folder, which install.sh keeps out of the tools' reach.
(cd "$connector" && git rev-parse --show-toplevel && cd "$(git rev-parse --git-common-dir)" && pwd -P) >"$out/source"
echo "Built in $out. Now run: sudo $out/deploy/install.sh --help"
