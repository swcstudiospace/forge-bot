#!/usr/bin/env bash
# Origin: wanda
# Run by elixir_test: elixir_test.sh ERL ELIXIR [EBIN_DIR ...] -- TEST.exs ...
set -euo pipefail

erl_bin="$(cd "$(dirname "$1")" && pwd)"
elixir_bin="$(cd "$(dirname "$2")" && pwd)"
shift 2

paths=()
while (($#)) && [[ "$1" != -- ]]; do
	paths+=(-pa "$1")
	shift
done
shift
(($#)) || {
	echo "no test files" >&2; exit 1
}

export PATH="$erl_bin:$elixir_bin:/usr/bin:/bin"
export HOME="$TEST_TMPDIR" LANG=C.UTF-8

# ExUnit is run by hand: its autorun passes when no test executes, and `elixir -r` passes when a
# test file has warnings.
run='
ExUnit.start(autorun: false)

case Kernel.ParallelCompiler.require(System.argv(), return_diagnostics: true) do
  {:ok, _, %{compile_warnings: [], runtime_warnings: []}} ->
    :ok

  _ ->
    IO.puts(:stderr, "the test files did not load cleanly: warnings are errors")
    exit({:shutdown, 1})
end

%{total: total, skipped: skipped, excluded: excluded, failures: failures} = ExUnit.run()

cond do
  failures > 0 ->
    exit({:shutdown, 2})

  total - skipped - excluded == 0 ->
    IO.puts(:stderr, "no test was executed")
    exit({:shutdown, 1})

  true ->
    :ok
end
'
exec elixir "${paths[@]}" -e "$run" -- "$@"
