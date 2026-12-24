Origin: wanda

# Fresh-install drill of the rebuilt canister

Run on 2026-12-24 (UTC) on a fresh local replica (`icp network start -d local`, gateway
`http://127.0.0.1:8000`), with `icp 1.11.0`, `rustc 1.100.1` and throwaway identities in a
separate `HOME`. Canister wasm sha256:
`46bf102f621f76e061f06981d7639dcb863a337e2731fd595e94d579d86a6144`.

| Step | Result |
| --- | --- |
| Install without an argument | refused (candid decode trap) |
| Install with `(vec {})` | refused: `init needs at least one controller` |
| Install with the anonymous principal | refused: anonymous and management principals not allowed |
| Install with `aaaaa-aa` | refused: same |
| Install with the controller | installed |
| `attest` by the reviewer before allowlisting | `Err: NotAllowlisted` |
| `attest` by the controller for the reviewer | `Err: CallerMismatch` |
| `set_reviewer_allowed` by the reviewer | `Err: caller is not a controller` |
| `set_reviewer_allowed` by the controller | `Ok`; `is_reviewer_allowed` is true |
| Outbox `submit`, `flush` | 1 delivered, 0 rejected, 0 pending |
| Outbox `verify` index 0 | OK, entry hash `719bf3ede57d8abb1734e322e4ba27285e4c3a55a731349512d8d110616052a7` |
| Outbox `verify` with another findings hash | refused: `findings_hash differs` |
| Same verdict submitted and flushed again | `count` stays 1; `log_root` is the entry hash |

The reviewer identity was exported with `icp identity export` (PKCS#8), which the outbox reads.
