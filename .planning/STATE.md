---
gsd_state_version: '1.0'
status: executing
progress:
  total_phases: 25
  completed_phases: 8
  total_plans: 8
  completed_plans: 8
  percent: 32
---

# Project State

## Project Reference

See: .planning/PROJECT.md (updated 2026-12-22)

**Core value:** A session given to Wanda is carried through to the end, on its own machine, surviving any crash without losing or repeating work.
**Current focus:** Phase 10

## Current Position

Phase: 10 of 25 (Wanda's own machine)
Plan: 10-01, built; its check on the server is left
Status: Waits on the owner to run deploy/guests/install.sh with root
Last activity: 2026-12-24 — phase 10: a guest for each session, tried on Nomad with Docker's ordinary runtime

Progress: [███░░░░░░░] 32%

## Accumulated Context

### Decisions

See PROJECT.md Key Decisions.

### Blockers/Concerns

- [Phase 2] The Session Provider's source is on the Muse machine and has not been read.
- [Phase 10] An Asterinas guest cannot create named pipes in the shared folder (03-01 summary).
- [Phase 10] Installing Kata and Nomad on the host needs the owner's root access.
- [Phase 10] The Asterinas guest through Nomad is untried until the install runs again.
- [CI] Only the runner pool has the Rattle compiler, so the Bazel job runs only there.
- [Phase 1] Merged below a review score of 5, on the owner's word.

## Session Continuity

Last session: 2026-12-24
Stopped at: phase 10 built, Linux guest checked; a second install and the Asterinas check are left
Resume file: None
