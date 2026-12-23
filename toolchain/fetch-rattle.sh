#!/usr/bin/env bash
# Origin: forge
# Puts the pinned Rattle source at .rattle, where MODULE.bazel expects it.
#   toolchain/fetch-rattle.sh                        clone the pinned commit
#   RATTLE_SRC=/path toolchain/fetch-rattle.sh       link a checkout that is already at that commit
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
commit="$(cat toolchain/RATTLE_COMMIT)"

if [[ ! -e .rattle ]]; then
	if [[ -n "${RATTLE_SRC:-}" ]]; then
		ln -s "$RATTLE_SRC" .rattle
	else
		git init -q .rattle
		git -C .rattle fetch -q --depth 1 https://github.com/anthropics/rattle "$commit"
		git -C .rattle checkout -q FETCH_HEAD
	fi
fi

head="$(git -C .rattle rev-parse HEAD)"
[[ "$head" == "$commit" ]] || { echo ".rattle is at $head, not the pinned $commit" >&2; exit 1; }
[[ -z "$(git -C .rattle status --porcelain --untracked-files=no)" ]] || { echo ".rattle has local changes" >&2; exit 1; }
echo "Rattle $commit is at .rattle"
