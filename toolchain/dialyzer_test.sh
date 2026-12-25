#!/usr/bin/env bash
# Origin: wanda
# Run by dialyzer_test: dialyzer_test.sh ERL ELIXIR EBIN_DIR ...
set -euo pipefail

erl_bin="$(cd "$(dirname "$1")" && pwd)"
lib="$(cd "$(dirname "$2")/../lib" && pwd)"
shift 2

export PATH="$erl_bin:/usr/bin:/bin"
export HOME="$TEST_TMPDIR" LANG=C.UTF-8

# The PLT is made here, not in a build action: it records the paths of the toolchain it was made
# from. Dialyzer needs Elixir's modules to read the debug info of Elixir beams. Exit status 2 means
# warnings, which analysing OTP's and Elixir's own modules raises.
plt="$TEST_TMPDIR/wanda.plt"
status=0
dialyzer --build_plt --output_plt "$plt" -pa "$lib/elixir/ebin" \
	--apps erts kernel stdlib crypto inets "$lib/elixir/ebin" "$lib/logger/ebin" >"$TEST_TMPDIR/plt.log" 2>&1 || status=$?
if [[ $status != 0 && $status != 2 ]]; then
	cat "$TEST_TMPDIR/plt.log" >&2
	exit "$status"
fi

exec dialyzer --no_check_plt --plt "$plt" -pa "$lib/elixir/ebin" \
	-Wunmatched_returns -Werror_handling -Wextra_return -Wmissing_return \
	"$@"
