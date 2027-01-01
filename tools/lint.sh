#!/usr/bin/env bash
# Origin: wanda
# Runs one pinned lint tool over the files git would publish. See tools/BUILD.bazel.
#   lint.sh GATE TOOL...
set -euo pipefail

gate=${1:?usage: lint.sh GATE TOOL...}
shift
tools=()
for tool; do tools+=("$(realpath -e "$tool")"); done

# The script is a link back into the checkout, two levels below its root.
root=${BUILD_WORKSPACE_DIRECTORY:-$(dirname "$(dirname "$(realpath -e "${BASH_SOURCE[0]}")")")}
cd "$root"
[[ "$(git rev-parse --show-toplevel)" -ef . ]] || {
  echo "$root is not the root of a git checkout" >&2
  exit 1
}

scratch=$(mktemp -d "${TEST_TMPDIR:-${TMPDIR:-/tmp}}/lint.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

# list PATHSPEC...: puts the matching files in `files`. Finding none fails, so a gate cannot pass
# by checking nothing.
list() {
  git ls-files -z --cached --others --exclude-standard -- "$@" >"$scratch/list"
  files=()
  while IFS= read -r -d '' file; do
    # A file that is deleted but not yet staged is still listed. A link is left out: a tool would
    # read, and print, what it points at, which may be outside the checkout.
    if [[ -f $file && ! -L $file ]]; then files+=("$file"); fi
  done <"$scratch/list"
  ((${#files[@]})) || {
    echo "no files match: $*" >&2
    exit 1
  }
}

python_files=('*.py')
shell_files=('*.sh')
bazel_files=('*BUILD' '*BUILD.bazel' '*.bzl' '*MODULE.bazel')
workflow_files=('.github/workflows/*.yml' '.github/workflows/*.yaml')
script_files=('*.js' '*.mjs' '*.cjs' '*.jsx' '*.ts' '*.mts' '*.cts' '*.tsx')

case $gate in
biome)
  # Lint, format and import order; settings in biome.json.
  list "${script_files[@]}"
  "${tools[0]}" ci --error-on-warnings --config-path "$root" -- "${files[@]}"
  ;;
ruff_check)
  list "${python_files[@]}"
  "${tools[0]}" check --no-cache --config ruff.toml -- "${files[@]}"
  ;;
ruff_format)
  list "${python_files[@]}"
  "${tools[0]}" format --check --diff --no-cache --config ruff.toml -- "${files[@]}"
  ;;
shellcheck)
  list "${shell_files[@]}"
  "${tools[0]}" --rcfile=.shellcheckrc -- "${files[@]}"
  ;;
shfmt)
  # With no style flags, shfmt takes its style from .editorconfig.
  list "${shell_files[@]}"
  "${tools[0]}" -d "${files[@]}"
  ;;
buildifier)
  list "${bazel_files[@]}"
  "${tools[0]}" -mode=check -lint=warn "${files[@]}"
  ;;
actionlint)
  # pyflakes is not pinned, so actionlint must not pick up the host's.
  list "${workflow_files[@]}"
  "${tools[0]}" -shellcheck "${tools[1]}" -pyflakes= "${files[@]}"
  ;;
zizmor)
  list "${workflow_files[@]}"
  "${tools[0]}" --offline --no-progress --strict-collection --config .github/zizmor.yml "${files[@]}"
  ;;
gitleaks)
  # A copy of the listed files only: the directory also holds fetched sources and build outputs.
  list .
  mkdir "$scratch/tree"
  printf '%s\0' "${files[@]}" | tar --null --verbatim-files-from -T - -cf - | tar -xf - -C "$scratch/tree"
  cd "$scratch/tree"
  "${tools[0]}" dir . --config "$root/.gitleaks.toml" --no-banner --redact --verbose
  ;;
format)
  list "${python_files[@]}"
  "${tools[0]}" format --no-cache --config ruff.toml -- "${files[@]}"
  list "${shell_files[@]}"
  "${tools[1]}" -w "${files[@]}"
  list "${bazel_files[@]}"
  "${tools[2]}" -mode=fix "${files[@]}"
  list "${script_files[@]}"
  "${tools[3]}" check --write --config-path "$root" -- "${files[@]}"
  ;;
*)
  echo "unknown gate: $gate" >&2
  exit 2
  ;;
esac
