#!/usr/bin/env bash
# Origin: forge
# Points the build at a compiler already on this host, such as a wrapper that runs it under QEMU.
#   toolchain/use-rattle.sh /path/to/rattle
# It must be built from the commit in toolchain/RATTLE_COMMIT. Writes local/ and user.bazelrc.
set -euo pipefail
compiler="$(realpath "${1:?usage: toolchain/use-rattle.sh /path/to/rattle}")"
[[ -x "$compiler" ]] || { echo "$compiler is not an executable" >&2; exit 1; }
cd "$(dirname "${BASH_SOURCE[0]}")/.."

mkdir -p local
cat >local/BUILD.bazel <<'BUILD'
# Origin: forge
load("@rules_shell//shell:sh_binary.bzl", "sh_binary")

sh_binary(
    name = "rattle",
    srcs = ["rattle.sh"],
    visibility = ["//visibility:public"],
)
BUILD
printf '#!/usr/bin/env bash\n# Origin: forge\nexec %q "$@"\n' "$compiler" >local/rattle.sh
chmod +x local/rattle.sh
printf 'build --@rattle//bazel:rattle=@@//local:rattle\n' >user.bazelrc
