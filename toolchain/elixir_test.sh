#!/usr/bin/env bash
# Origin: forge
# Run by elixir_test: elixir_test.sh ERL ELIXIR [LIB.ex ...] -- TEST.exs ...
set -euo pipefail

erl_bin="$(cd "$(dirname "$1")" && pwd)"
elixir_bin="$(cd "$(dirname "$2")" && pwd)"
shift 2

libs=()
while (($#)) && [[ "$1" != -- ]]; do
	libs+=("$1")
	shift
done
shift
(($#)) || { echo "no test files" >&2; exit 1; }
requires=()
for file; do requires+=(-r "$file"); done

export PATH="$erl_bin:$elixir_bin:/usr/bin:/bin"
export HOME="$TEST_TMPDIR" LANG=C.UTF-8

ebin="$TEST_TMPDIR/ebin"
mkdir -p "$ebin"
if ((${#libs[@]})); then
	elixirc --warnings-as-errors -o "$ebin" "${libs[@]}"
fi
# ExUnit runs when the files are read, and exits non-zero if a test fails.
exec elixir -pa "$ebin" -e 'ExUnit.start()' "${requires[@]}"
