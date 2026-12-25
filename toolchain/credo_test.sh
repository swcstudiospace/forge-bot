#!/usr/bin/env bash
# Origin: wanda
# Run by credo_test: credo_test.sh ERL ELIXIR CREDO_EBIN CONFIG SOURCE.ex ...
set -euo pipefail

erl_bin="$(cd "$(dirname "$1")" && pwd)"
elixir_bin="$(cd "$(dirname "$2")" && pwd)"
ebin=$3
config=$4
shift 4

export PATH="$erl_bin:$elixir_bin:/usr/bin:/bin"
export HOME="$TEST_TMPDIR" LANG=C.UTF-8

# The sources are arguments: Credo replaces --files-included with its arguments, and with none of
# them falls back to its default paths. --config-file, so that no .credo.exs above is merged in.
log=$TEST_TMPDIR/credo.log
elixir -pa "$ebin" -e 'Credo.CLI.main(System.argv())' -- --strict --config-file "$config" "$@" | tee "$log"

# A run over other files, or none, would pass too.
count="$# files"
(($# > 1)) || count="1 file"
grep -qF " on $count)" "$log" || {
	echo "credo did not check exactly the $# files it was given" >&2
	exit 1
}
