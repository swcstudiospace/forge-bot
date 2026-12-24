#!/usr/bin/env bash
# Origin: wanda
# Points the build at the compiler that this repository publishes for the commit in
# toolchain/RATTLE_COMMIT. Rattle publishes no binary of its own, so without it CI could not build
# core/. Run it after toolchain/fetch-rattle.sh.
#   toolchain/use-release-rattle.sh OWNER/REPOSITORY
set -euo pipefail
# The published compiler and the commit it was built from. After moving toolchain/RATTLE_COMMIT,
# publish that compiler and change both.
published=3237c1496bb7566637d2bacf51c67d8c984d4e56
sha256=f33002fbf311d44a0c1d4df229dbcbed5bdb06e401a992fb12f615fdc35747e0
repository="${1:?usage: toolchain/use-release-rattle.sh OWNER/REPOSITORY}"
cd "$(dirname "${BASH_SOURCE[0]}")/.."

[[ $repository =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || {
	echo "$repository is no OWNER/REPOSITORY" >&2; exit 2
}
commit="$(<toolchain/RATTLE_COMMIT)"
[[ $commit == "$published" ]] || {
	echo "no compiler is published for $commit; see $0" >&2; exit 1
}
# A directory of its own: what an earlier step left behind is never run.
compiler="$(mktemp -d)/rattle"
curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --max-time 600 --max-filesize 200000000 \
	-o "$compiler" "https://github.com/$repository/releases/download/rattle-$commit/rattle-x86_64-linux"
echo "$sha256  $compiler" | sha256sum -c -
chmod +x "$compiler"
toolchain/use-rattle.sh "$compiler"
