# Plan 11-01 summary

**Built and merged (PR #45). On the server, 27 December 2026 (Sydney), a scripted MCP client passed every check against a connector that the real installer had set up. The live Claude Duet task (backlog 11.4) stays open: it needs the DNS name and a deploy.**

## What was run

`connector/deploy/install.sh --access work`, with `{"tools":{"shell":"ask"}}` as the owner's policy and nginx's and Let's Encrypt's folders laid over in a mount namespace; then `connector/bin/check.mjs` against the front on 127.0.0.1.

| Check | Result |
|---|---|
| Sign in with OAuth, `tools/list` | Pass |
| The owner signs in on `/approvals` | Pass |
| A file written, then read | Pass |
| An approved `shell` call runs, a denied one is refused | Pass |
| The same `call_id` again: the same answer, run once | Pass |
| A request aborted mid-call and sent again with its `call_id`: run once | Pass |
| A task created, taken, worked on, reported and read back | Pass |
| The nginx site, asked from an address outside the allow list | `/approvals` 200, `/tasks` 401, `/mcp` 403 |
| `--uninstall --purge`, then `guests_live_test` | Nothing of the connector's left; both kernels pass |

Also: `bazel test //:dialyzer_test //connector/... //host/... //tools/...` 27/27, `npm test` 66/66.

## Found in review, and fixed before the merge

- A task holding half of a character (a lone surrogate) would have dropped the front's line to the bridge. The front refuses it.
- Approval arguments were cut at 64 KiB, which could hide a path. They are shown whole, the shortest first, and invisible or reordering characters as escapes.
- A page elsewhere could lock the owner out of signing in. A cross-site sign-in is refused.
- The wait for an approval did not count against a command's time, so an approved command could be cut off midway. It now gets only what is left.
- A cancel could miss its call where a later client reused the request id, and an approval could still start a call as its deadline passed. Both are closed.

The review gate asks for a Muse score of 5, and the owner waived it. PR #45 was merged with no Muse score, as the reviewer's providers failed, and with every other check green; the correctness and security reviews above stood in for it.

## Known limits

- A command approved late has less time; `job_start` is for long work.
- `--uninstall` restarts Nomad and returns before it answers, so for a few seconds after it a guest cannot be started.
