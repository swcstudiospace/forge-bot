# Plan 06-01 summary

Built as planned. Checked on the Wanda server (no AVX2), 24 December 2026 (Sydney):

| Check | Result |
|---|---|
| `toolchain/test.sh`: the core with its proofs and Rattle tests | Passes |
| `core/conformance`: transcripts against the core under QEMU | Passes, with two new ones for `queued`, `resume` and recorded outcomes |
| `core/session`: whole turns, the core and the session killed before and after each of a turn's commits | Passes, 20 runs in a row |
| `host`: journal, lease and projection | Passes, 20 runs in a row |

Choices that SPEC left open:

- The host drives the core in lockstep, with an `echo` behind each event, so it knows what each event led to.
- The core's `open` takes the whole durable queue. SPEC section 4 names a `resume` event; here it is a field of `open`, so that no input can arrive between the two.
- A call whose outcome was journalled before the process died is reported `ok` or `failed`, not `unknown`.
- A turn that did not complete holds the queue until the next input, so a failing request is not repeated.
- The journal is one file of checksummed frames. A commit is atomic. The lease is a file for each epoch.

Not built here: what `docs/HOST.md` lists under "What this does not do", the guest executor, a real model, and branching.
