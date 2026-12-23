# Plan 04-01 summary

Built as planned. Checked on the Forge server (no AVX2), 23 December 2026 (Sydney):

| Check | Result |
|---|---|
| `bazel build //core/protocol:forge_protocol //core/main:forge_core`, with proofs | Passes. The first run, which also proves Rattle's libraries, took 21 minutes under QEMU |
| Rattle tests of the protocol crate, under QEMU | 3 of 3 pass |
| `core/echo`: host against the core under QEMU | 9 tests pass: echo up to 1 MiB, every refusal and exit status, 2,000 noise frames, 3,000 damaged documents compared with Elixir's decoder |
| `host` tests, against `cat` and `sh` | Pass |

Changes from the plan:

- The decimal writer is recursive. Its size, in `proofs/Invariants.antt`, is the number itself.
- `toolchain/test.sh` now also runs the other tests under `core/` on a processor without AVX2.

Not checked: a run on a processor with AVX2.

Added after the merge: the owner chose to put the compiler in the runner pool's image, and CI now builds, proves and tests `core/` there.
