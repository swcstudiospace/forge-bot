#!/usr/bin/env bash
# Origin: wanda
# Fails when rust.toolchain(...) in MODULE.bazel differs from the one in the pinned Rattle's.
#   rust_drift_test.sh WANDA_MODULE_BAZEL RATTLE_MODULE_BAZEL
set -euo pipefail

settings() {
	local block
	block="$(sed -n '/^rust\.toolchain($/,/^)$/{/^[[:space:]]*#/d;p;}' "$1")"
	# An empty block on both sides would compare equal and check nothing.
	[[ -n "$block" ]] || {
		echo "$1: no rust.toolchain(...) block" >&2; return 1
	}
	printf '%s\n' "$block"
}

ours="$(settings "$1")"
theirs="$(settings "$2")"
if ! diff -u --label MODULE.bazel --label .rattle/rattle/MODULE.bazel \
	<(printf '%s\n' "$ours") <(printf '%s\n' "$theirs"); then
	echo "copy Rattle's rust.toolchain settings into MODULE.bazel" >&2
	exit 1
fi
