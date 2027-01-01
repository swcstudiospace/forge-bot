# Plan 12-01 summary

**Built in PR #48. A scripted session past a 4,000-token window compacts, keeps every call with its result, and gets an early detail back with `history_search`. No real model provider exists, so only scripted sessions have a window.**

## What was run (28 December 2026)

| Check | Result |
|---|---|
| `bazel test //...` on the server | 45/49; the other 4 are the Rattle unit-test targets |
| Those 4 targets under `qemu-x86_64` (the server has no AVX2) | 23/23 |
| Property test: 3,000 seeded context shapes against the real core | Rounds stay whole, the first is never cut, a plan strictly shrinks |
| Acceptance tests through the host and the core | Recovery by search, byte-identical prefix across a restart and a tool change, one overflow retry, summary and fallback |
| `check_plan.py`, `check_provenance.py` | Pass |

## Found in review, and fixed before the merge

- A job read or a failed result counted as replacing an earlier one, so job output and the only copy of a file could be dropped.
- A trimmed `write` still claimed every line as shown, so `edit` accepted lines the model could no longer see.
- Parallel `history_search` calls each loaded the whole journal; a session now answers them one at a time.
- A cut that kept the latest input could grow the context and repeat at every request; such a cut is now left out, and its range is still dropped and trimmed.
- The fallback note could lose the calls made, and showed runtime input as the operator's.
- A declared tool named `history_search` was silently answered from the journal; the name is now reserved.
- Smaller: a wide or atom-keyed result, and searching JSON escapes instead of the text.

The review gate asks for a Muse score of 5 (SPEC section 14), and the owner waived it for this phase on 28 December 2026. The reviews above stood in for it.

## Known limits

- A token is estimated as a quarter of the message's external-format size.
- A first input too large for the window fails every turn of that session: the first round is never cut.
- Results of commands that are run again are treated as replaced, as reads are.
- Bridged (Claude Duet) sessions have no window and no `history_search` over MCP.
