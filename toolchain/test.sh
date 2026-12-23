#!/usr/bin/env bash
# Origin: forge
# Runs every test on this host: `bazel test //...` where the processor has AVX2. Without it, Rattle's
# test script starts harness executables that the processor cannot run, so those run under QEMU.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

if grep -qw avx2 /proc/cpuinfo; then
	exec bazel test //...
fi

bazel test -- //... -//core/...
# Each rattle_test as "package:name".
tests="$(bazel query 'kind("_crate_test rule", //core/...)' --output=label)"
[[ -n "$tests" ]] || { echo "no Rattle tests found" >&2; exit 1; }
wrappers="$(mktemp -d)"
trap 'rm -rf -- "$wrappers"' EXIT
for label in $tests; do
	package="${label#//}"
	name="${package#*:}"
	package="${package%:*}"
	bazel build "$label"
	runfiles="$(realpath "bazel-bin/$package/$name.sh.runfiles")"
	out="$(realpath "bazel-bin/$package")"
	for harness in "${name}_harness" "${name}_io_harness"; do
		printf '#!/bin/sh\nexec qemu-x86_64 -cpu max "%s" "$@"\n' "$out/$harness" >"$wrappers/$harness"
		chmod +x "$wrappers/$harness"
	done
	list="$(find "$out" -maxdepth 1 -name '*.test-list' | head -n 1)"
	bash "$runfiles/rattle+/bazel/run_tests.sh" "$wrappers/${name}_harness" "$wrappers/${name}_io_harness" "$list"
done
