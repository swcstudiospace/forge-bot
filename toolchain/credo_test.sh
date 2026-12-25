#!/usr/bin/env bash
# Origin: wanda
# Run by credo_test: credo_test.sh ERL ELIXIR CREDO_EBIN CONFIG SOURCE.ex ...
set -euo pipefail

erl_bin="$(cd "$(dirname "$1")" && pwd)"
elixir_bin="$(cd "$(dirname "$2")" && pwd)"
ebin=$3
config=$4
shift 4

included=()
for source; do
	included+=(--files-included "$source")
done

export PATH="$erl_bin:$elixir_bin:/usr/bin:/bin"
export HOME="$TEST_TMPDIR" LANG=C.UTF-8

# --config-file, so that no .credo.exs above the runfiles is merged in.
exec elixir -pa "$ebin" -e 'Credo.CLI.main(System.argv())' -- --strict --config-file "$config" "${included[@]}"
