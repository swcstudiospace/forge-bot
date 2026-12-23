# Plan 01-01 summary

Built as planned. Checked on the Forge server (no AVX2), 23 December 2026 (Sydney):

| Check | Result |
|---|---|
| `bazel test -- //... -//core/...` from an export of the index into an empty folder, lockfile enforced | 2 targets pass |
| `toolchain/test.sh`, Rattle tests under QEMU | 2 of 2 tests pass |
| Provenance gate and its tests | 9 tests pass, gate ok |
| Plan check | ok |

Not checked: a plain `bazel test //...` on a processor with AVX2.

Changes from the plan:

- `scripts/check_plan.py` no longer scans `MODULE.bazel.lock` for addresses, because module versions look like them. It still scans it for secrets.
- The Rattle smoke crate is unproved.

Open for the owner: CI does not build or test `core/`, so the merge gate does not cover Rattle code yet.
