# Plan 05-01 summary

Built as planned. Checked on the Wanda server (no AVX2), 24 December 2026 (Sydney):

| Check | Result |
|---|---|
| `bazel build` of `core/turn`, `core/protocol` and `core/main`, with proofs | Passes. A first run, which also proves Rattle's libraries, took 36 minutes under QEMU |
| Rattle tests of the turn and protocol crates, under QEMU | 3 of 3 pass in each |
| `core/conformance`: transcripts against the core under QEMU | 21 transcripts pass and replay to the same bytes; SPEC 5.2 (1) to (12) each have one |
| `core/echo` and `host` tests | Pass |

Choices that SPEC left open:

- Journal rows carry ids, names, arguments and statuses, never message text or tool output, so no effect outgrows a frame. The host already holds the bytes.
- A reply cut for length with calls is asked for again, at most twice in a row; with none, the turn ends.
- A tool that the policy does not name is denied.
- `tool.interrupt` is a new effect, added to SPEC section 4.
- Arguments are checked for being an object with the required names. Full schema validation comes with the tools.

Not built here: the A-B-A-B cycle, unchanged-polling and open-plan-step guards of SPEC section 5.4, and token and time budgets. No phase names them yet.

Proofs show that the crates never panic and always finish a step. The invariants are checked by transcripts, not proved.
