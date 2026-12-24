# Plan 07-01 summary

Built as planned. Checked on the Wanda server (no AVX2), 24 December 2026 (Sydney):

| Check | Result |
|---|---|
| `toolchain/test.sh`: every test, the core with its proofs included | Passes |
| `guest/executor`: the protocol, confinement and process groups | Passes, with Go's race detector, repeated |
| `host`: the tools against the real executor | Passes, repeated |
| `core/session`: read, edit and shell through the real core and executor; the session, the turn and the executor killed | Passes, repeated |

Choices that SPEC left open:

- The executor is Go: its standard library holds a confined file tree (`os.Root`), process groups and JSON, so the guest carries no third-party code, and it links statically.
- The work tree is confined by `os.Root`, which resolves links beneath the tree's own handle. A path is cleaned by its text first.
- Every `write` names what it replaces, by hash or as `absent`. There is no blind overwrite.
- `edit` replaces one exact piece of text. Hashline edits are Phase 8.
- `shell` asks for approval by default.

The stand-in confines file requests, not commands. `docs/EXECUTOR.md` lists this and what else is not built.
