#!/usr/bin/env bash
# Origin: wanda
# Runs every test on this host: `bazel test //...` where the processor has AVX2. Without it, Rattle's
# test script starts harness executables that the processor cannot run, so those run under QEMU.
# Arguments are Bazel options for every build and test, such as --config=ci.
#
# CI runners have AVX2, so CI never takes the QEMU path, which relies on names inside Rattle's rules.
# After changing toolchain/RATTLE_COMMIT, run this script on a processor without AVX2.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

if grep -qw avx2 /proc/cpuinfo; then
	exec bazel test "$@" //...
fi

command -v qemu-x86_64 >/dev/null || {
	echo "qemu-x86_64 is needed on a processor without AVX2" >&2; exit 1
}
bazel test "$@" -- //... -//core/...
# Each rattle_test as "package:name".
tests="$(bazel query 'kind("_crate_test rule", //core/...)' --output=label)"
[[ -n "$tests" ]] || {
	echo "no Rattle tests found" >&2; exit 1
}
# The other tests under core/ start the core themselves, under QEMU where they have to.
others="$(bazel query 'tests(//core/...) except kind("_crate_test rule", //core/...)' --output=label)"
[[ -n "$others" ]] || {
	echo "no core tests found" >&2; exit 1
}
mapfile -t others <<<"$others"
bazel test "$@" -- "${others[@]}"
wrappers="$(mktemp -d)"
trap 'rm -rf -- "$wrappers"' EXIT
for label in $tests; do
	package="${label#//}"
	name="${package#*:}"
	package="${package%:*}"
	bazel build "$@" "$label"
	runfiles="$(realpath "bazel-bin/$package/$name.sh.runfiles")"
	out="$(realpath "bazel-bin/$package")"
	for harness in "${name}_harness" "${name}_io_harness"; do
		printf '#!/usr/bin/env bash\nexec qemu-x86_64 -cpu max %q "$@"\n' "$out/$harness" >"$wrappers/$harness"
		chmod +x "$wrappers/$harness"
	done
	# The runfiles of one rattle_test hold the list of its own crate and no other.
	mapfile -t lists < <(find "$runfiles/" -name '*.test-list')
	((${#lists[@]} == 1)) || {
		echo "$label: found ${#lists[@]} test lists, not one" >&2; exit 1
	}
	bash "$runfiles/rattle+/bazel/run_tests.sh" "$wrappers/${name}_harness" "$wrappers/${name}_io_harness" "${lists[0]}"
done
