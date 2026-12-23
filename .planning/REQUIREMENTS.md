# Requirements: Forge

**Defined:** 2026-12-22
**Core Value:** A session given to Forge is carried through to the end, on Forge's own machine, and survives any crash or restart without losing or repeating work.

## v1 Requirements

### Foundation

- [ ] **FND-01**: `bazel test //...` passes from a clean checkout with a committed lockfile
- [ ] **FND-02**: A pull request cannot merge without green checks and a Muse review of 5/5
- [ ] **FND-03**: Every upstream source is pinned by commit with its licence, and CI fails on a ported file with no recorded origin

### Risk spikes

- [ ] **SPK-01**: One prompt reaches Muse through the Session Provider path and its reply returns to a program the owner controls, with the steps recorded
- [ ] **SPK-02**: An Asterinas guest boots under Kata on the target server and runs shell, Git and Python, with a Linux guest as the control

### Core

- [ ] **CORE-01**: The core and host exchange versioned, length-framed frames, and the JSON parser returns a value or an error for every input
- [ ] **CORE-02**: A turn follows the specified order and ends with exactly one reason from the closed set
- [ ] **CORE-03**: Every tool call gets exactly one result row in call order, including skipped, denied, cancelled and truncated calls
- [ ] **CORE-04**: The same snapshot and event sequence always produces the same effects

### Host

- [ ] **HOST-01**: The assistant call row is durable before its first tool starts
- [ ] **HOST-02**: Killing the core or host at any journal boundary loses no accepted input and repeats no side effect
- [ ] **HOST-03**: A crash-looping session is given up durably and is not revived on boot
- [ ] **HOST-04**: Steering, aside, follow-up and continuation inputs are delivered at their boundaries and survive restart

### Guest

- [ ] **EXEC-01**: The executor answers every request with exactly one final frame and streams output as it arrives
- [ ] **EXEC-02**: No request reads or writes outside its work tree, including through links
- [ ] **EXEC-03**: Each session's tools run in its own guest with no network unless granted
- [ ] **EXEC-04**: The guest kernel is selected by configuration (Asterinas or Linux) with no code change

### Tools and policy

- [ ] **TOOL-01**: File read, write, list and search work in the guest with limits and clear errors
- [ ] **TOOL-02**: Edits are rejected when the file changed or the lines were never shown
- [ ] **TOOL-03**: Shell commands and background jobs stream output and are killed as a process group on timeout or cancel
- [ ] **TOOL-04**: Every tool declares its effect class, and batch scheduling and plan mode derive from it
- [ ] **TOOL-05**: External actions are denied and risky ones ask by default, failing closed

### Session Provider and Space

- [ ] **SP-01**: A session created from KanbanOS or the Space runs in Forge and reports back to it
- [ ] **SP-02**: A dropped connection resumes without a lost or doubled turn
- [ ] **SP-03**: The Space shows a Forge session's progress and can answer an approval, authorised on the server
- [ ] **SP-04**: Forge takes over the Space's work from Omega Prime with a tested way back

### Context, memory and skills

- [ ] **CTX-01**: A session longer than the model's window continues through compaction without splitting a call from its result
- [ ] **CTX-02**: The prompt prefix stays byte-identical between turns
- [ ] **SKL-01**: Curated memory stays within its limits and past sessions are searchable
- [ ] **SKL-02**: Skills load on demand, and agent-written changes are locked, scanned and can be rolled back
- [ ] **SKL-03**: A restricted review after a reply can improve a skill and is cancelled by the next operator message

### Subagents and long-running work

- [ ] **AGT-01**: Subagents run as supervised sessions within depth and concurrency limits, and a dead one is never reported as complete
- [ ] **AGT-02**: A goal finishes only when its checks pass, and the agent cannot edit those checks
- [ ] **AGT-03**: A schedule never fires twice across a crash
- [ ] **AGT-04**: A session that stops making progress parks with a reason instead of looping
- [ ] **AGT-05**: Parity transcripts against Omega Prime's live loop pass, and every deliberate difference is listed

### Plugins

- [ ] **PLG-01**: A plugin attaches through one manifest and passes the conformance suite, and its crash does not affect a session
- [ ] **PLG-02**: Realm and Substrate work with Forge under their own identity
- [ ] **PLG-03**: Ultrathink plans a Forge prompt and its plan reaches the session
- [ ] **PLG-04**: Core and Swarm run their work in Forge sessions

### Deployment and hardening

- [ ] **OPS-01**: Nomad runs host and guests from Terraform-managed jobs, with secrets from Vault only
- [ ] **OPS-02**: Images are built reproducibly and referenced by digest
- [ ] **OPS-03**: Vagrant brings up a local cluster running the same jobs, and Boundary access and Waypoint releases each have a working path without them
- [ ] **QLT-01**: A long soak with injected faults ends with no lost or repeated work
- [ ] **QLT-02**: A release carries an SBOM and provenance and passes a security review

## v2 Requirements

- **HA-01**: Three-node control plane and shared, fenced journal storage
- **LSP-01**: Language server and debugger tools in the guest
- **FACT-01**: Workflow "factory" runs (from prime-agent)
- **ADV-01**: A second model as advisor

## Out of Scope

| Feature | Reason |
|---|---|
| Model provider implementations | The Session Provider supplies model work |
| Product UI, TUI | The Space and KanbanOS are the interfaces |
| Telegram, Discord, X | Not agent logic |
| Evot source code | No licence file |

## Traceability

| Requirement | Phase | Status |
|---|---|---|
| FND-01, FND-02, FND-03 | 1 | Pending |
| SPK-01 | 2 | Pending |
| SPK-02 | 3 | Pending |
| CORE-01 | 4 | In review |
| CORE-02, CORE-03, CORE-04 | 5 | Pending |
| HOST-01, HOST-02, HOST-03, HOST-04 | 6 | Pending |
| EXEC-01, EXEC-02 | 7 | Pending |
| TOOL-01, TOOL-02, TOOL-03 | 8 | Pending |
| TOOL-04, TOOL-05 | 9 | Pending |
| EXEC-03, EXEC-04 | 10 | Pending |
| SP-01, SP-02 | 11 | Pending |
| CTX-01, CTX-02 | 12 | Pending |
| SKL-01, SKL-02 | 13 | Pending |
| SKL-03 | 14 | Pending |
| AGT-01 | 15 | Pending |
| AGT-02, AGT-03, AGT-04 | 16 | Pending |
| AGT-05 | 17 | Pending |
| PLG-01 | 18 | Pending |
| PLG-02 | 19 | Pending |
| PLG-03 | 20 | Pending |
| PLG-04 | 21 | Pending |
| SP-03 | 22 | Pending |
| SP-04 | 23 | Pending |
| OPS-01, OPS-02, OPS-03 | 24 | Pending |
| QLT-01, QLT-02 | 25 | Pending |

**Coverage:** 45 v1 requirements, 45 mapped to phases, 0 unmapped.

---
*Requirements defined: 2026-12-22*
