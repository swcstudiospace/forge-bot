# Plan 09-01 summary

Built as planned. Checked on the Wanda server (no AVX2), 24 December 2026 (Sydney):

| Check | Result |
|---|---|
| `toolchain/test.sh`: every test, the core with its proofs included | Passes |
| `core/turn`: every class, declaration and mode against SPEC section 7 | Passes |
| `core/conformance` 21 to 24: asks and denials, plan mode, a change of mode during a turn, repeats | Passes |
| `host` and `core/session`: the rules, an unreadable policy, plan mode after a kill, questions | Passes, repeated |

Choices that SPEC left open:

- A `write` with no declared decision asks. `edit` and `write` declare `allow`, since the guest keeps them in the work tree.
- The operator's rules replace a tool's declared decision, and may let commands run unasked. They cannot let an external action run unasked, or anything but a read run in plan mode.
- When the rules cannot be read, every tool is denied, reads too: a rule that denied a read would otherwise be lost.
- A change of mode reaches a running turn. It does not end a call or a job that is already running.
- `clarify` is a read, so it works in plan mode, and a new message sets it aside.

Not proved: the policy function is total, and its verdicts are checked for every input by a test rather than by a proof.
