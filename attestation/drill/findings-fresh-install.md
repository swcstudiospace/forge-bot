Origin: wanda

# Fresh-install drill of the rebuilt canister

Run on 2026-12-25 (UTC) on a fresh local replica (`icp network start -d local`, gateway
`http://127.0.0.1:8000`), with `icp 1.11.0`, `rustc 1.100.1` and throwaway identities in a
separate `HOME`. Canister wasm sha256:
`68d1bbad2583634cebdc2c4cd4c0fbdce483d583f7fc073cffa4c05eaa7ca672`.

| Step | Result |
| --- | --- |
| Install without an argument | refused (candid decode trap) |
| Install with `(vec {})` | refused: `init needs at least one controller` |
| Install with the anonymous principal | refused: anonymous and management principals not allowed |
| Install with `aaaaa-aa` | refused: same |
| Install with the controller | installed |
| `attest` by the reviewer before allowlisting | refused at ingress: `Canister rejected the message` |
| `attest` by the controller for the reviewer | `Err: CallerMismatch` |
| `set_reviewer_allowed` by the reviewer before allowlisting | refused at ingress |
| `set_reviewer_allowed` by the controller | `Ok`; `is_reviewer_allowed` is true |
| Outbox `submit`, `flush` | 1 delivered, 0 rejected, 0 pending |
| Outbox `verify` index 0 | OK, entry hash `c8ab506a291ba1e395302d8434a79a11abbb9186c9ed2813e1fa7c04f0ff21b4` |
| Outbox `verify` with another findings hash | refused: `findings_hash differs` |
| Same verdict submitted and flushed again | `count` stays 1; `log_root` is the entry hash |
| A stranger's `count` and an anonymous `get_attestation`, as queries | answered |
| A stranger's `verify_attestation`; an anonymous `attest` | refused at ingress |

The reviewer identity was exported with `icp identity export` (PKCS#8), which the outbox reads.
