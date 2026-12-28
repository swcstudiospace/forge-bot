# Phase 12 context: context and compaction

Requirements CTX-01 and CTX-02; backlog 12.1 to 12.4; SPEC sections 6.2 and 9.

## Where this applies

Only a session that Wanda drives (a `Wanda.Provider`) has a window to outgrow. A bridged session
(SPEC 13.3) has none: Claude Duet keeps its own context, so the connector sets no window and its
sessions are never compacted. Every session gets a frozen prefix.

## Decisions

- **The core plans, the host carries out.** `compact.plan` is a question to the core, answered in
  any state like `edit.check`, not an event of the turn. It sees kinds and sizes only, never
  content. This keeps the turn machine and its proofs unchanged. SPEC section 4's `compact.request`
  effect is replaced by it.
- **Ladder** (SPEC 9): at 80% of the window, down to 50%: drop the bodies of useless and old
  results; trim old replies and their arguments; replace the middle rounds with a summary, or with a
  deterministic note when there is none; if still over the window, trim the newest results. A step
  that would not shrink is left out.
- **Useless** (SPEC 6.1) is what a later result of the same tool with the same arguments replaces.
- **The journal keeps everything.** Compaction is journalled as entries that change the projection.
  `history_search` reads the journal without them.
- **The prefix** (system prompt and tool definitions) is journalled once and every request is built
  from that entry. A later change is announced in a message. The core still judges calls by the
  current tools and policy.
- **Overflow** is `{:error, :context_overflow}` from the provider. The host compacts hard and asks
  once more; the core is not told.
- **`history_search`** is added to a host's tools when it has a window.

## Not in this phase

Memory snapshot in the prefix and search over past sessions (Phase 13); a real provider.

## Merge rule

The owner asked on 28 December 2026 to merge this phase without a Muse review score of 5 (SPEC
section 14), with every other check green.
