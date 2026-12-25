<!-- Origin: wanda -->
# Forge attestation (Component A, Phase 0 spike)

One attestation per completed Forge review, in an append-only, hash-chained log
on the Internet Computer. The chain witnesses, it never holds: nothing in Forge
blocks on it.

- `canister/`: the Rust canister.
- `outbox/`: the runner-side client.
- `forge-attestation.did`: the interface.
- `build-canister.sh`: builds `forge-attestation.wasm` and prints its sha256.

## Interface

| Method | Kind | Purpose |
| --- | --- | --- |
| `attest(input)` | update | Append; returns the log index. |
| `set_reviewer_allowed(principal, bool)` | update, controller | Edit the reviewer allowlist. |
| `set_controller(principal, bool)` | update, controller | Rotate controllers. The last one cannot be removed. |
| `is_reviewer_allowed(principal)` | query | |
| `count()`, `log_root()` | query | Log length; tip hash (64 zeros when empty). |
| `get_attestation(index)` | query | |
| `find_by_pr(repo, pr, after)` | query | At most 100 entries in log order; pass the last index as `after` for the next page. |
| `verify_attestation(index, findings_hash)` | update | Consensus-certified check of one entry and its link to the previous one. |

The canister takes update messages only from its controllers and allowlisted
reviewers, so that no one else can spend its cycles; anyone can use the queries
(with `icp canister call --query`, since `icp` sends an update by default).

`attest` accepts only a call made by `reviewer_principal` itself, and only while
that principal is allowlisted. The allowlist starts empty. Resubmitting an
identical verdict returns its existing index. `score` is `0/5` to `5/5`,
`verdict` is `pass` or `changes-requested`, `commit_sha` is 40 or 64 hex
characters, `findings_hash` is 64 hex characters, and `repo` and `ci_run_id` are
1 to 128 bytes without control characters. Hex is stored in lowercase. The log
holds at most 1,000,000 entries.

`entry_hash` is SHA-256 over the previous entry hash (32 zero bytes for entry
0), the log index as a big-endian u64, and then each of `repo`, `pr`,
`commit_sha`, `reviewer_principal`, `score`, `verdict`, `findings_hash`,
`ci_run_id`, `timestamp` and `attested_by`, each as its byte length (big-endian
u64) followed by its bytes; numbers are written in decimal. The tip hash is the
canister's certified data.

## Local replica drill

Run from `attestation/`. It needs `icp`, the `wasm32-unknown-unknown` target and
two identities: a controller and a reviewer.

```sh
icp network start -d
icp identity new drill-controller --storage plaintext
icp identity new drill-reviewer --storage plaintext
CONTROLLER=$(icp identity principal --identity drill-controller)
REVIEWER=$(icp identity principal --identity drill-reviewer)

./build-canister.sh
icp canister create forge-attestation -e local --identity drill-controller
icp canister install forge-attestation -e local --identity drill-controller \
  --mode install --wasm ./forge-attestation.wasm \
  --args "(vec { principal \"$CONTROLLER\" })"
icp canister call forge-attestation set_reviewer_allowed "(\"$REVIEWER\", true)" \
  -e local --identity drill-controller
```

Install traps without `--args`, and on an empty list or one containing the
anonymous or management principal.

Then deliver and check one verdict as the reviewer:

```sh
(umask 077; icp identity export drill-reviewer > reviewer.pem)
CANISTER=$(icp canister status forge-attestation -e local -i)
cat > verdict.json <<JSON
{"repo":"owner/repo","pr":1,"commit_sha":"$(printf 'a%.0s' {1..40})",
 "reviewer_principal":"$REVIEWER","score":"5/5","verdict":"pass",
 "findings_hash":"$(printf 'b%.0s' {1..64})","ci_run_id":"drill-1"}
JSON
outbox() { cargo run --locked -q -p forge-attestation-outbox -- "$@"; }

outbox submit  --data-dir outbox-data --file verdict.json
outbox pending --data-dir outbox-data
outbox flush   --data-dir outbox-data --url http://localhost:8000 \
  --canister "$CANISTER" --identity reviewer.pem
outbox verify  --url http://localhost:8000 --canister "$CANISTER" \
  --identity reviewer.pem --index 0 --findings-hash "$(printf 'b%.0s' {1..64})"

icp network stop
```

## Outbox

- `submit` checks a verdict file and queues it. It touches no network.
- `pending` prints the number of queued verdicts.
- `flush` delivers the queue. A chain outage or a missing allowlist entry leaves
  verdicts pending and never fails the caller.
- `verify` reads an entry back, recomputes its hash and asks the canister to
  certify it.

The identity file must be owned by the caller with mode `0600` or stricter.
The URL must be HTTPS, or HTTP to a loopback host.

## Receipt

The fresh-install drill receipt is in `drill/findings-fresh-install.md`.
