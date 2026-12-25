#!/usr/bin/env bash
# Origin: wanda
# Puts the pinned Rattle source at .rattle, where MODULE.bazel expects it, and refuses one that holds
# anything but that commit.
#   toolchain/fetch-rattle.sh                        fetch the pinned commit from GitHub
#   RATTLE_SRC=/path toolchain/fetch-rattle.sh       fetch it from a checkout on this host
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
commit="$(cat toolchain/RATTLE_COMMIT)"

fail() {
	echo ".rattle $1; remove it and run this again" >&2
	exit 1
}

if [[ ! -e .rattle && ! -L .rattle ]]; then
	# Made aside and then moved, so an interrupted run leaves nothing that passes for a checkout.
	partial="$(mktemp -d .rattle-partial.XXXXXX)"
	trap 'rm -rf -- "$partial"' EXIT
	git init -q "$partial"
	git -C "$partial" fetch -q --depth 1 "${RATTLE_SRC:-https://github.com/anthropics/rattle}" "$commit"
	git -C "$partial" checkout -q FETCH_HEAD
	mv -- "$partial" .rattle
	trap - EXIT
fi

[[ -d .rattle/.git && ! -L .rattle ]] || fail "is not a checkout of its own"
head="$(git -C .rattle rev-parse --verify HEAD)" || fail "has no commit"
[[ "$head" == "$commit" ]] || fail "is at $head, not the pinned $commit"
extra="$(git -C .rattle status --porcelain --untracked-files=all --ignored)"
[[ -z "$extra" ]] || fail "holds files that are not in the pinned commit"
echo "Rattle $commit is at .rattle"
