#!/usr/bin/env bash
# Origin: wanda
# Runs the pinned govulncheck over a module of this checkout. See tools/nogo/BUILD.bazel.
#   govulncheck.sh GO GOVULNCHECK GO_MOD
set -euo pipefail

usage="usage: govulncheck.sh GO GOVULNCHECK GO_MOD"
go=$(realpath -e "${1:?$usage}")
govulncheck=$(realpath -e "${2:?$usage}")
# The test runs outside the sandbox, so this link leads back into the checkout.
module=$(dirname "$(realpath -e "${3:?$usage}")")

scratch=$(mktemp -d "${TEST_TMPDIR:-${TMPDIR:-/tmp}}/vuln.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

GOROOT=$(dirname "$(dirname "$go")")
export GOROOT
export PATH="$GOROOT/bin:$PATH"
# Nothing of the host's Go settings or caches is used.
export HOME="$scratch" GOCACHE="$scratch/cache" GOMODCACHE="$scratch/mod"
export GOENV=off GOWORK=off GOTOOLCHAIN=local GOFLAGS=-mod=readonly CGO_ENABLED=0

"$govulncheck" -C "$module" -test ./...
