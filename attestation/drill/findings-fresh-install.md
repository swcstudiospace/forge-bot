Origin: wanda

# Fresh-install drill of the rebuilt canister

Run on 2026-12-25 (UTC) on a fresh local replica (`icp network start -d local`, gateway
`http://127.0.0.1:8000`), with `icp 1.11.0`, `rustc 1.100.1` and throwaway identities in a
separate `HOME`. Canister wasm sha256:
`de0289e14366a5112955236d9f18b02435c4924f2ab9e4a7430e9bc75f1a48c3`.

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
| Outbox `verify` index 0 | OK, entry hash `54478dbe82b3c9322677bed34ebaa81f9be46c9ef3ea75d6ba24302d7ab180ac` |
| Outbox `verify` with another findings hash | refused: `findings_hash differs` |
| Same verdict submitted and flushed again | `count` stays 1; `log_root` is the entry hash |

The reviewer identity was exported with `icp identity export` (PKCS#8), which the outbox reads.
