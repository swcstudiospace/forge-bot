# Wanda

## What This Is

Wanda is one bot that rebuilds Omega Prime from the ground up and merges the agent logic of Omega Prime, oh-my-pi, prime-agent, Hermes Agent and Evot. It is written in Rattle, Erlang/OTP and Elixir, built with Bazel, runs tool calls on a machine of its own, and takes work from the Omega Prime Space and KanbanOS. It is for its owner, who runs it as the first bot of the Autonogrammer Ecosystem.

## Core Value

A session given to Wanda is carried through to the end, with its tools on Wanda's own machine, and survives any crash or restart without losing or repeating work.

## Requirements

### Validated

(None yet. Ship to validate.)

### Active

See [REQUIREMENTS.md](REQUIREMENTS.md).

### Out of Scope

- Model provider implementations: Claude Duet drives the loop, and Wanda serves its tools over MCP.
- Terminal or web product UI beyond a small status page: the Space and KanbanOS are the interfaces.
- Chat channels (Telegram, Discord, X): not agent logic.
- KanbanOS itself: it sits above Wanda.
- Copying Evot code: it has no licence file.

## Context

- Specification: [docs/SPEC.md](../docs/SPEC.md). The source reviews behind it are kept outside this public repository.
- Omega Prime today is mainly an MCP tool host; its Python loop runs in delegated children and evals, and its context compaction is not wired in. Long-running sessions are new design, not a port.
- An earlier owner-approved design (Rattle core, model gateway, guest machine; branch `docs/rattle-core-spec` of Omega-Prime) is carried forward and widened with Erlang/OTP and plugins.

## Constraints

- **Stack:** Rattle core, Erlang/OTP and Elixir/Phoenix host, Bazel. Owner's choice.
- **Isolation:** tool calls run in a guest: Asterinas in Kata preferred, Linux guest as fallback.
- **Deployment:** a Nomad cluster using the HashiCorp tools.
- **Hardware:** on a host without AVX2, Rattle binaries run under user-mode QEMU.
- **Merge:** pull requests to `main` with all checks green and a Muse review of 5/5.
- **Approvals:** no install, port exposure, service change, spend or message without the owner's approval.
- **Times:** Sydney time.

## Key Decisions

| Decision | Rationale | Outcome |
|---|---|---|
| Rattle core is pure and one process per run; OTP owns sessions, supervision, timers and the journal | Rattle cannot start processes, has no TLS or JSON, and aborts on panic | Proposed |
| Core talks to the host over an Erlang port, not a NIF | A NIF fault kills the BEAM | Proposed |
| Claude Duet drives the loop; Wanda serves its tools over MCP | The owner's choice; no model provider is needed | Decided |
| Plugins attach to the host, out of process | None of the five can load into Rattle; all have process or socket entry points | Proposed |
| Public repository `swcstudiospace/forge-bot` | Separates Wanda's numbering and gates from Omega Prime; the owner keeps repositories public | Decided |
| Source reviews stay out of the repository | They describe weak points of running systems | Proposed |
| AGPL-3.0 | Wanda ports Omega Prime code | Proposed |
| Use the whole HashiCorp set, including Vagrant, Boundary and Waypoint | Owner's choice; the last two are unmaintained, so never the only path | Decided |
| Build the walking skeleton and both risk spikes first | The two unproven links (Muse round trip, since dropped; Asterinas guest) could change the design | Proposed |

---
*Last updated: 2026-12-24 after the decision on who drives the loop*
