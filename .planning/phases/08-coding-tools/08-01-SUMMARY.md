# Plan 08-01 summary

Built as planned. Checked on the Forge server (no AVX2), 24 December 2026 (Sydney):

| Check | Result |
|---|---|
| `toolchain/test.sh`: every test, the core with its proofs included | Passes |
| `guest/executor`: the protocol, line reads, search, jobs and process groups | Passes, with Go's race detector, repeated |
| `core/edit`: the planner against a line-by-line check of every one-part edit of a short file | Passes |
| `host` and `core/session`: the tools, stale and unseen edits, a job waited on and ended, steering that ends a wait | Passes, repeated |

Choices that SPEC left open:

- The core decides an edit from line numbers alone (`edit.check`); the host matches and splices. No file content crosses the core's 1 MiB frames.
- What a model was shown is read from its journalled context, so it holds after a restart and needs no store of its own. Results from the reply that asks for the edit do not count.
- A result shows lines with a tag, the start of the file's SHA-256; the full hash is compared before writing.
- `write` replaces a file only when all of its current version was shown.
- The text mode of `edit` forgives white space at line ends and one shift of indentation, and nothing else.
- Jobs live in the executor. A wait is class `read`, so steering can interrupt it.

Not proved: the planner is total, and its verdicts are tested rather than proved. `docs/EXECUTOR.md` lists this and what else is not built.
