// Origin: wanda
//! Forge verdict-attestation canister (Component A, Phase 0 spike).
//!
//! Append-only attestation log on the Internet Computer. One entry per
//! completed Forge review. Entries form a SHA-256 hash chain; the chain root
//! is published as the canister's certified data on every write, and
//! `verify_attestation` is an update call so its answer is consensus-certified.
//!
//! Design law (forge-icp-design/DESIGN-NOTE.md): the chain witnesses, it never
//! holds. Nothing in Forge blocks on this canister. This crate depends on ZERO
//! Anda code, deliberately.

use candid::{CandidType, Decode, Encode, Principal};
use ic_stable_structures::memory_manager::{MemoryId, MemoryManager, VirtualMemory};
use ic_stable_structures::storable::Bound;
use ic_stable_structures::{DefaultMemoryImpl, StableBTreeMap, StableCell};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::borrow::Cow;
use std::cell::RefCell;

const MAX_RECORD_BYTES: u32 = 8_192;
/// Upper bound on entries scanned by one `find_by_pr*` query call, so a
/// growing log cannot trap the call. Older entries remain reachable through
/// `find_by_pr_page` windows / `get_attestation`.
const MAX_SCAN_PER_CALL: u64 = 100;
/// F-62 (pre-mainnet hardening): per-reviewer quota on distinct entries.
/// `attest` admits any non-anonymous caller asserting itself, so without a
/// cap one principal could flood the log/storage/cycles. Idempotent
/// resubmissions (dedup hits) do not consume quota. Replace/supplement
/// with a controller-managed allowlist before any mainnet deployment (W3).
const MAX_ATTESTATIONS_PER_REVIEWER: u64 = 10_000;

/// F-71: hard global bound on total entries, independent of how many
/// (free-to-mint) reviewer principals exist. The per-reviewer quota alone
/// only slows storage/cycles exhaustion per identity; this cap bounds the
/// log itself however many identities are created.
const MAX_TOTAL_ATTESTATIONS: u64 = 1_000_000;

fn quota_exceeded(current: u64) -> bool {
    current >= MAX_ATTESTATIONS_PER_REVIEWER
}

fn global_cap_exceeded(total: u64) -> bool {
    total >= MAX_TOTAL_ATTESTATIONS
}

/// F-71/F-77: reviewer-allowlist gate, fail-closed. Only a listed
/// principal may attest — an empty allowlist admits nobody (including
/// after the controller delists the last reviewer), so a canister
/// reachable before allowlist population cannot be flooded by
/// free-to-mint principals up to the global cap. The controller must
/// list reviewers via `set_reviewer_allowed` before any attestation.
fn attest_gate_allows(allowlist_empty: bool, is_listed: bool) -> bool {
    // F-33: enforce fail-closed here, not only in callers — an empty
    // allowlist admits nobody even if a stale map entry were reported
    // as listed, so the empty check can never become dead/masked logic.
    !allowlist_empty && is_listed
}

/// F-38: orphan adoption heals REVIEWER_COUNTS by incrementing it, so it
/// must respect the same per-reviewer quota as a fresh append — an
/// orphan must not push a reviewer already at the cap to MAX+1.
fn orphan_adoption_allowed(reviewer_count: u64) -> bool {
    !quota_exceeded(reviewer_count)
}

/// F-33: orphan adoption writes the dedup promise before the reviewer
/// increment; reject (visibly, at write time) any index/total that
/// cannot pack instead of assert-trapping inside the promise insert on
/// every retry for that reviewer.
fn orphan_adoption_packable(orphan_idx: u64, reviewer_count: u64) -> bool {
    dedup_packable(orphan_idx, reviewer_count.saturating_add(1))
}

/// F-61: a `verify_attestation*` call may walk at most one bounded window
/// to the tip; farther entries are verified by clients chaining
/// `verify_attestation_range` windows, never by one unbounded walk.
fn within_verify_window(log_index: u64, tip: u64) -> bool {
    tip >= log_index && tip - log_index <= MAX_SCAN_PER_CALL
}

/// F-28 (round-3): total recompute budget for any one deep
/// verify/dedup walk. Equal to one scan window so *every* call —
/// including `chain_window` after its <=100-entry window walk and
/// `prev_root_for` — stays within the documented <=100 bound and
/// cannot trap on a long log. Walks needing more fail closed;
/// clients chain bounded windows (explicit end roots, caller-side)
/// instead of one call walking thousands of entries.
const MAX_CHAIN_WALK_PER_CALL: u64 = MAX_SCAN_PER_CALL;

/// F-15: true iff recomputing successors `[end, target)` from `root`
/// (the recomputed root at the end of a window) lands exactly on
/// `target_root`, within the walk budget.
fn forward_walk_ties(
    end: u64,
    target: u64,
    target_root: [u8; 32],
    mut root: [u8; 32],
) -> bool {
    if target <= end || target - end > MAX_CHAIN_WALK_PER_CALL {
        return false;
    }
    for i in end..target {
        let Some(e) = get_attestation(i) else {
            return false;
        };
        if e.log_index != i {
            return false;
        }
        match recompute_entry(&e, &root) {
            Some(r) => root = r,
            None => return false,
        }
    }
    root == target_root
}

/// F-15: true iff recomputing `[anchor_next, log_index)` from the
/// anchor root lands exactly on `start_root` (the root a window
/// starting at `log_index` recomputes from), within the walk budget.
fn anchor_walk_ties(
    anchor_next: u64,
    anchor_root: [u8; 32],
    log_index: u64,
    start_root: [u8; 32],
) -> bool {
    if anchor_next == 0 || log_index < anchor_next {
        return false;
    }
    if log_index - anchor_next > MAX_CHAIN_WALK_PER_CALL {
        return false;
    }
    let mut root = anchor_root;
    for i in anchor_next..log_index {
        let Some(e) = get_attestation(i) else {
            return false;
        };
        if e.log_index != i {
            return false;
        }
        match recompute_entry(&e, &root) {
            Some(r) => root = r,
            None => return false,
        }
    }
    root == start_root
}

/// F-45: structured `attest` rejection reasons returned in-band as a
/// candid `result`, instead of trapping the update call. `Transient`
/// covers canister-side states that clear on their own or on retry
/// (delisting is `NotAllowlisted`, an inconclusive reconcile);
/// `QuotaExceeded`/`GlobalCapExceeded` are terminal (counts are
/// monotonic, no decrement path) and the outbox counts them toward
/// quarantine like delivery errors (F-68);
/// `InvalidInput`/`CallerMismatch` describe
/// the submission itself. Clients must treat `Transient` rejections as
/// retryable (entry stays pending), never as poison.
#[derive(CandidType, Deserialize, Clone, Debug, PartialEq)]
pub enum AttestError {
    CallerMismatch,
    InvalidInput(String),
    NotAllowlisted,
    QuotaExceeded,
    GlobalCapExceeded,
    Transient(String),
}

fn attest_error_message(e: &AttestError) -> String {
    match e {
        AttestError::CallerMismatch => {
            "attest: caller is not the reviewer principal".to_string()
        }
        AttestError::InvalidInput(m) => format!("attest: invalid input: {m}"),
        AttestError::NotAllowlisted => {
            "attest: reviewer is not on the allowlist".to_string()
        }
        AttestError::QuotaExceeded => format!(
            "attest: reviewer quota exceeded ({MAX_ATTESTATIONS_PER_REVIEWER} entries)"
        ),
        AttestError::GlobalCapExceeded => format!(
            "attest: global attestation cap reached ({MAX_TOTAL_ATTESTATIONS} entries)"
        ),
        AttestError::Transient(m) => m.clone(),
    }
}

#[derive(CandidType, Deserialize, Clone, Debug, PartialEq)]
pub struct AttestationInput {
    pub repo: String,
    pub pr: u64,
    pub commit_sha: String,
    pub reviewer_principal: String,
    pub score: String,
    pub verdict: String,
    pub findings_hash: String,
    pub ci_run_id: String,
}

#[derive(CandidType, Deserialize, Clone, Debug, PartialEq)]
pub struct Attestation {
    pub log_index: u64,
    pub repo: String,
    pub pr: u64,
    pub commit_sha: String,
    pub reviewer_principal: String,
    pub score: String,
    pub verdict: String,
    pub findings_hash: String,
    pub ci_run_id: String,
    pub timestamp: u64,
    /// Principal that submitted the record (transport identity).
    pub attested_by: String,
    /// Hash-chain link: entry hash of the previous entry (hex); for genesis,
    /// the hex of the 32 zero-byte genesis root.
    pub prev_hash: String,
    /// This entry's hash-chain hash (hex).
    pub entry_hash: String,
}

impl Attestation {
    fn from_input(
        input: &AttestationInput,
        log_index: u64,
        timestamp: u64,
        attested_by: String,
        prev_hash: String,
        entry_hash: String,
    ) -> Self {
        Attestation {
            log_index,
            repo: input.repo.clone(),
            pr: input.pr,
            commit_sha: input.commit_sha.clone(),
            reviewer_principal: input.reviewer_principal.clone(),
            score: input.score.clone(),
            verdict: input.verdict.clone(),
            findings_hash: input.findings_hash.clone(),
            ci_run_id: input.ci_run_id.clone(),
            timestamp,
            attested_by,
            prev_hash,
            entry_hash,
        }
    }
}

impl ic_stable_structures::Storable for Attestation {
    fn to_bytes(&self) -> Cow<'_, [u8]> {
        Cow::Owned(Encode!(self).expect("attestation candid encode"))
    }
    fn into_bytes(self) -> Vec<u8> {
        Encode!(&self).expect("attestation candid encode")
    }
    fn from_bytes(bytes: Cow<'_, [u8]>) -> Self {
        // F-38: corrupt stable storage must not trap every query forever.
        // `Storable::from_bytes` cannot return Err, so decode failure yields
        // a sentinel (log_index=u64::MAX) that verify rejects instead of panic.
        Decode!(bytes.as_ref(), Attestation).unwrap_or_else(|_| Attestation {
            log_index: u64::MAX,
            repo: "<corrupt-record>".to_string(),
            pr: 0,
            commit_sha: String::new(),
            reviewer_principal: String::new(),
            score: String::new(),
            verdict: String::new(),
            findings_hash: String::new(),
            ci_run_id: String::new(),
            timestamp: 0,
            attested_by: String::new(),
            prev_hash: String::new(),
            entry_hash: String::new(),
        })
    }
    const BOUND: Bound = Bound::Bounded {
        max_size: MAX_RECORD_BYTES,
        is_fixed_size: false,
    };
}

/// True iff `caller` may attest as `reviewer_principal`: the transport
/// caller must be the reviewer itself. There is no controller bypass
/// (F-35): canister controllers may not attest on a reviewer's behalf.
pub fn is_authorized_caller(caller: &str, reviewer_principal: &str) -> bool {
    let (Ok(caller), Ok(reviewer)) = (
        Principal::from_text(caller),
        Principal::from_text(reviewer_principal),
    ) else {
        return false;
    };
    // F-27: the management canister can never authenticate as a user
    // identity, so it can never be a reviewer/caller (dead allowlist entry).
    let management = Principal::from_text("aaaaa-aa").expect("management principal");
    caller != Principal::anonymous()
        && caller != management
        && reviewer != Principal::anonymous()
        && reviewer != management
        && caller == reviewer
}

fn check_field(name: &str, value: &str, max: usize) -> Result<(), String> {
    if value.is_empty() || value.len() > max || value.chars().any(|c| c.is_control()) {
        return Err(format!("{name} must be 1..={max} bytes without control chars"));
    }
    Ok(())
}

fn is_hex_of_len(value: &str, lens: &[usize]) -> bool {
    lens.contains(&value.len()) && value.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Reject malformed/oversized input before it is candid-encoded into the
/// bounded stable record (F-3). `findings_hash` must be a SHA-256 hex digest;
/// `commit_sha` a git SHA-1 (40 hex) or SHA-256 (64 hex) digest.
pub fn validate_input(input: &AttestationInput) -> Result<(), String> {
    check_field("repo", &input.repo, 128)?;
    check_field("reviewer_principal", &input.reviewer_principal, 128)?;
    // F-27: reject the management principal (`aaaaa-aa`) too — no user
    // identity can authenticate as it, so it can never attest.
    let management = Principal::from_text("aaaaa-aa").expect("management principal");
    match Principal::from_text(&input.reviewer_principal) {
        Ok(p) if p != Principal::anonymous() && p != management => {}
        _ => {
            return Err(
                "reviewer_principal must be a valid non-anonymous principal".to_string(),
            )
        }
    }
    check_field("score", &input.score, 16)?;
    // F-37: score/verdict are Forge's closed vocabulary, not free text:
    // score is "0/5".."5/5", verdict is "pass" or "changes-requested".
    // (The canister still cannot know the review was honest; it only
    // rejects self-asserted strings outside Forge's vocabulary.)
    let sb = input.score.as_bytes();
    if sb.len() != 3 || !(b'0'..=b'5').contains(&sb[0]) || sb[1] != b'/' || sb[2] != b'5' {
        return Err("score must be \"0/5\"..=\"5/5\"".to_string());
    }
    check_field("verdict", &input.verdict, 32)?;
    if input.verdict != "pass" && input.verdict != "changes-requested" {
        return Err("verdict must be \"pass\" or \"changes-requested\"".to_string());
    }
    check_field("ci_run_id", &input.ci_run_id, 128)?;
    if !is_hex_of_len(&input.commit_sha, &[40, 64]) {
        return Err("commit_sha must be 40 or 64 hex chars".to_string());
    }
    if !is_hex_of_len(&input.findings_hash, &[64]) {
        return Err("findings_hash must be 64 hex chars".to_string());
    }
    Ok(())
}

/// Canonical principal text (`Principal::to_text()`): undashed/uppercase
/// spellings of the same principal map to one stored form (F-57), so
/// `attested_by == reviewer_principal` and the dedup key are spelling-
/// independent. Unparseable values pass through (validation rejects them).
pub fn canonical_principal(value: &str) -> String {
    Principal::from_text(value)
        .map(|p| p.to_text())
        .unwrap_or_else(|_| value.to_string())
}

/// Canonicalize hex digests to lowercase before storage/dedup/hash-chain,
/// so an uppercase submission stores the canonical lowercase digest that
/// standard tooling and `verify_attestation` comparisons produce.
/// Also canonicalizes `reviewer_principal` to `to_text()` form (F-57).
pub fn normalize_input(input: &mut AttestationInput) {
    input.commit_sha.make_ascii_lowercase();
    input.findings_hash.make_ascii_lowercase();
    input.reviewer_principal = canonical_principal(&input.reviewer_principal);
}

fn update_field(h: &mut Sha256, field: &str) {
    h.update((field.len() as u64).to_be_bytes());
    h.update(field.as_bytes());
}

/// Pure hash-chain step: SHA-256 over the previous root, the stored
/// `prev_hash` link, and every field of the new entry. Deterministic;
/// unit-tested on the host.
pub fn chain_hash(
    prev_root: &[u8; 32],
    prev_hash: &str,
    log_index: u64,
    input: &AttestationInput,
    timestamp: u64,
    attested_by: &str,
) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(prev_root);
    update_field(&mut h, prev_hash);
    h.update(log_index.to_be_bytes());
    for field in [
        input.repo.as_str(),
        &input.pr.to_string(),
        input.commit_sha.as_str(),
        input.reviewer_principal.as_str(),
        input.score.as_str(),
        input.verdict.as_str(),
        input.findings_hash.as_str(),
        input.ci_run_id.as_str(),
        &timestamp.to_string(),
        attested_by,
    ] {
        h.update((field.len() as u64).to_be_bytes());
        h.update(field.as_bytes());
    }
    h.finalize().into()
}

pub fn genesis_root() -> [u8; 32] {
    [0u8; 32]
}

/// Idempotency key over every input field: an identical resubmission (e.g.
/// an outbox flush retried after a crash between on-chain ack and local
/// persist) returns the original log index instead of a duplicate entry.
fn dedup_key(input: &AttestationInput, attested_by: &str) -> String {
    // Hex fields are case-insensitive digests: the same digest in upper
    // case must hit the same dedup entry, not create a duplicate.
    let commit_sha = input.commit_sha.to_ascii_lowercase();
    let findings_hash = input.findings_hash.to_ascii_lowercase();
    // F-57: spelling variants of the reviewer principal dedup together.
    let reviewer_principal = canonical_principal(&input.reviewer_principal);
    // F-18: canonicalize the submitter too, so every dedup/allowlist/quota
    // key agrees on one spelling regardless of the injected caller text.
    let attested_by = canonical_principal(attested_by);
    let mut h = Sha256::new();
    for field in [
        input.repo.as_str(),
        &input.pr.to_string(),
        commit_sha.as_str(),
        reviewer_principal.as_str(),
        input.score.as_str(),
        input.verdict.as_str(),
        findings_hash.as_str(),
        input.ci_run_id.as_str(),
        attested_by.as_str(),
    ] {
        update_field(&mut h, field);
    }
    hex::encode(h.finalize())
}

/// True iff `entry` is the stored form of the submission `key` names.
fn entry_matches_dedup_key(entry: &Attestation, key: &str) -> bool {
    entry.log_index != u64::MAX && dedup_key(&entry_input(entry), &entry.attested_by) == key
}

/// DEDUP value packing: low 32 bits are the log index; the next 31 bits
/// are the reviewer total *after* counting this entry; the top bit is
/// the COUNTED flag. The DEDUP insert (promise, flag clear) is written
/// before the REVIEWER_COUNTS increment, so a trap between the two
/// writes leaves an uncounted promise that a dedup-hit retry heals;
/// after the increment the value is rewritten with COUNTED set so later
/// retries are no-ops. Legacy values (pre-packing) have zero high bits
/// and promise nothing. Log indices stay below 2^32 under
/// `MAX_TOTAL_ATTESTATIONS`; reviewer totals are far below 2^31.
const DEDUP_COUNTED_FLAG: u64 = 1 << 63;

/// F-21: packing truncates, so reject indices/totals that would wrap
/// instead of silently aliasing a different entry on a dedup hit.
fn dedup_packable(log_index: u64, counted_total: u64) -> bool {
    log_index < (1u64 << 32) && counted_total < (1u64 << 31)
}

fn dedup_packed_value(log_index: u64, counted_total: u64) -> u64 {
    assert!(
        dedup_packable(log_index, counted_total),
        "dedup index/total overflow packing"
    );
    DEDUP_COUNTED_FLAG | ((counted_total & 0x7FFF_FFFF) << 32) | (log_index & 0xFFFF_FFFF)
}

fn dedup_promise_value(log_index: u64, counted_total: u64) -> u64 {
    assert!(
        dedup_packable(log_index, counted_total),
        "dedup index/total overflow packing"
    );
    ((counted_total & 0x7FFF_FFFF) << 32) | (log_index & 0xFFFF_FFFF)
}

fn dedup_log_index(packed: u64) -> u64 {
    packed & 0xFFFF_FFFF
}

fn dedup_counted_total(packed: u64) -> u64 {
    (packed >> 32) & 0x7FFF_FFFF
}

fn dedup_is_counted(packed: u64) -> bool {
    packed & DEDUP_COUNTED_FLAG != 0
}

/// Reviewer total after healing a dedup-hit retry (F-9). A COUNTED value
/// was fully applied to REVIEWER_COUNTS, so the retry is a no-op beyond
/// never lowering the stored total. An uncounted promise means the
/// trapped entry itself may not be counted — even if a different
/// distinct entry committed in between and raised the count to this
/// entry's promised total — so healing accounts for this entry itself:
/// at least `promised`, and at least `current + 1`. (If a trap struck
/// after the count increment but before the COUNTED rewrite, this
/// over-counts by one; that direction fails safe for the quota cap.)
/// Legacy zero-promise values heal nothing.
fn healed_reviewer_count(current: u64, packed: u64) -> u64 {
    let promised = dedup_counted_total(packed);
    if dedup_is_counted(packed) {
        current.max(promised)
    } else if promised == 0 {
        current
    } else {
        // F-44: append and orphan adoption write the promise, then the
        // increment, then COUNTED. A trap before the increment followed
        // by a different entry raising the count to `promised` is
        // indistinguishable at heal time from a trap after the
        // increment, so max(current, promised) can permanently
        // undercount this entry (repeatable per trap/interleave).
        // Heal to at least current+1 instead: exact when this entry
        // was never counted (with or without an interleave), and at
        // most one over when it already was — the fail-safe direction
        // for a quota cap.
        promised.max(current.saturating_add(1))
    }
}

fn genesis_checkpoint_bytes() -> Vec<u8> {
    let mut v = 0u64.to_be_bytes().to_vec();
    v.extend_from_slice(&genesis_root());
    v
}

/// First entry in iteration order that is valid and matches `key`.
/// Callers pass entries newest-first, so a buried orphan (F-16) is
/// found even after later verdicts were attested on top of it. The scan
/// is bounded to the newest `MAX_SCAN_PER_CALL` entries (F-25), matching
/// the per-call bound used elsewhere: an orphan buried deeper than the
/// window is not adopted, so `attest` cost never grows with log size.
/// Items are owned `(K, V)` pairs, as `StableBTreeMap::iter()` yields.
fn find_orphan_index(
    entries: impl Iterator<Item = (u64, Attestation)>,
    key: &str,
    is_valid: impl Fn(u64, &Attestation) -> bool,
) -> Option<u64> {
    // Cheap dedup-key match first: full chain validation runs only for
    // a matching candidate, never for every scanned entry.
    // Bounded to the newest `MAX_SCAN_PER_CALL` entries (F-1): an
    // unbounded scan costs O(n) SHA-256 + principal parses per
    // dedup-miss `attest` and traps as the log grows, bricking new
    // attestations. An orphan buried deeper than the window is not
    // adopted here; it becomes reachable again as the checkpoint
    // anchor advances on later writes, and failing to adopt only
    // risks a duplicate entry, never an unbounded trap.
    entries
        .take(MAX_SCAN_PER_CALL as usize)
        .find(|(k, v)| entry_matches_dedup_key(v, key) && is_valid(*k, v))
        .map(|(k, _)| k)
}

/// Index of an orphaned duplicate of `key` anywhere in the log: a prior
/// `attest` trapped after LOG/ROOT/COUNT but before DEDUP and
/// REVIEWER_COUNTS, so a retry dedup-misses yet must converge to the
/// orphan instead of appending the same verdict again. Scanning only
/// the tip (F-16) missed orphans buried under later entries.
fn orphan_index(key: &str) -> Option<u64> {
    // F-19: advance the checkpoint at most once here (write path only,
    // before scanning), never inside the validation closure: mutating
    // state per candidate during the scan could move the anchor over
    // forked entries before they are checked, and one window per
    // candidate still missed a buried orphan behind a lagging anchor.
    if let Some(tip) = log_tip() {
        advance_checkpoint_toward(tip);
    }
    LOG.with(|l| {
        let log = l.borrow();
        find_orphan_index(log.iter().rev(), key, |k, v| {
            dedup_entry_trusted(k, v)
        })
    })
}

type Memory = VirtualMemory<DefaultMemoryImpl>;

thread_local! {
    static MEMORY_MANAGER: RefCell<MemoryManager<DefaultMemoryImpl>> =
        RefCell::new(MemoryManager::init(DefaultMemoryImpl::default()));

    static LOG: RefCell<StableBTreeMap<u64, Attestation, Memory>> = RefCell::new(
        StableBTreeMap::init(
            MEMORY_MANAGER.with(|m| m.borrow().get(MemoryId::new(0)))
        )
    );

    static ROOT: RefCell<StableCell<Vec<u8>, Memory>> = RefCell::new(
        StableCell::init(
            MEMORY_MANAGER.with(|m| m.borrow().get(MemoryId::new(1))),
            genesis_root().to_vec(),
        )
    );

    static COUNT: RefCell<StableCell<u64, Memory>> = RefCell::new(
        StableCell::init(
            MEMORY_MANAGER.with(|m| m.borrow().get(MemoryId::new(2))),
            0u64,
        )
    );

    static DEDUP: RefCell<StableBTreeMap<String, u64, Memory>> = RefCell::new(
        StableBTreeMap::init(
            MEMORY_MANAGER.with(|m| m.borrow().get(MemoryId::new(3)))
        )
    );

    /// F-62: distinct-entry count per reviewer principal (quota).
    static REVIEWER_COUNTS: RefCell<StableBTreeMap<String, u64, Memory>> = RefCell::new(
        StableBTreeMap::init(
            MEMORY_MANAGER.with(|m| m.borrow().get(MemoryId::new(4)))
        )
    );

    /// F-71: controller-managed reviewer allowlist (canonical principal
    /// text -> true). Presence in the map is what gates `attest`.
    static ALLOWLIST: RefCell<StableBTreeMap<String, bool, Memory>> = RefCell::new(
        StableBTreeMap::init(
            MEMORY_MANAGER.with(|m| m.borrow().get(MemoryId::new(5)))
        )
    );

    /// F-16/F-24/F-44: controllers authorized to manage the allowlist,
    /// seeded ONLY at init from the explicit `(vec principal)` install
    /// argument (`derive_init_controllers`), which rejects empty lists
    /// and anonymous/management-canister entries. NEVER seeded from
    /// `ic_cdk::caller()`: at init that caller is the management
    /// canister (`aaaaa-aa`), which no user identity can authenticate
    /// as, so caller-seeding bricks a fresh install (and a first-caller
    /// claim path would let a stranger seize the allowlist). Never
    /// learned from a `canister_status` query response either (a single
    /// replica can serve a forged query answer).
    static CONTROLLERS: RefCell<StableBTreeMap<String, bool, Memory>> = RefCell::new(
        StableBTreeMap::init(
            MEMORY_MANAGER.with(|m| m.borrow().get(MemoryId::new(7)))
        )
    );

    /// F-10: checkpoint anchor for bounded validation — 8-byte BE next
    /// unverified index followed by the 32-byte chain root after the
    /// last checkpoint-validated entry (genesis anchor initially).
    /// Entries before the anchor were validated when the checkpoint
    /// advanced through them; entries at/after it are validated by a
    /// bounded forward walk from the anchor, never a genesis walk.
    static CHECKPOINT: RefCell<StableCell<Vec<u8>, Memory>> = RefCell::new(
        StableCell::init(
            MEMORY_MANAGER.with(|m| m.borrow().get(MemoryId::new(6))),
            genesis_checkpoint_bytes(),
        )
    );

    /// F-13/F-16: per-entry certification persisted at write/checkpoint
    /// time (hex root). Written only by `attest` append (predecessor
    /// validated against trusted anchor/ROOT) and by
    /// `advance_checkpoint` walking recompute-linked from genesis or
    /// from a certified predecessor, so a deep entry can be trusted
    /// O(1) when its recomputed root equals its certification and the
    /// trusted (ROOT-tied) anchor covers it — no unbounded walk, and
    /// a tampered self-consistent entry mismatches its certification.
    static CERTIFIED: RefCell<StableBTreeMap<u64, String, Memory>> = RefCell::new(
        StableBTreeMap::init(
            MEMORY_MANAGER.with(|m| m.borrow().get(MemoryId::new(8)))
        )
    );
}

fn current_root() -> [u8; 32] {
    // F-36: short/corrupt ROOT (migration, partial write) pads with zeros
    // instead of panicking on `v[..32]` and trapping every call.
    ROOT.with(|r| {
        let v = r.borrow().get().clone();
        let mut out = [0u8; 32];
        let n = v.len().min(32);
        out[..n].copy_from_slice(&v[..n]);
        out
    })
}

/// Publish the persisted chain root as certified data. Called on every
/// write, on dedup hits, and from `post_upgrade` (upgrades clear certified
/// data, so it must be restored from `ROOT` or certified reads stay stale).
fn publish_root() {
    // Host tests exercise the attest path against stable structures
    // without a replica (F-26); certified-data publication is a no-op
    // off-wasm and unconditional on-chain.
    #[cfg(target_arch = "wasm32")]
    ic_cdk::api::certified_data_set(current_root().to_vec());
    #[cfg(not(target_arch = "wasm32"))]
    let _ = current_root();
}

/// F-116/F-117: reconcile COUNT/ROOT with the LOG tip after a trap or
/// power loss mid-`attest` (stable writes are not atomic as a group) and
/// after upgrades. COUNT re-derives from the last stored index so an
/// index is never reused over a surviving entry; ROOT re-derives from
/// the tip `entry_hash` so a short/corrupt ROOT cannot permanently
/// diverge `log_root` from the chain tip.
fn stored_entry_root(entry: &Attestation) -> Option<[u8; 32]> {
    let bytes = hex::decode(&entry.entry_hash).ok()?;
    if bytes.len() != 32 {
        return None;
    }
    let mut root = [0u8; 32];
    root.copy_from_slice(&bytes);
    Some(root)
}

/// Self-consistency of one stored entry (F-9): matching index, reviewer
/// binding, and a recomputed chain hash equal to the stored
/// `entry_hash`; genesis additionally anchors to the zero root.
fn stored_entry_self_valid(idx: u64, entry: &Attestation) -> bool {
    if entry.log_index != idx || !binding_ok(entry) {
        return false;
    }
    let Some(stored) = stored_entry_root(entry) else {
        return false;
    };
    if recomputed_entry_root(entry) != Some(stored) {
        return false;
    }
    idx != 0
        || entry
            .prev_hash
            .eq_ignore_ascii_case(&hex::encode(genesis_root()))
}

/// Persisted checkpoint anchor `(next_unverified_index, root_after_last_validated)`.
/// A short/corrupt cell falls back to the genesis anchor.
fn checkpoint_anchor() -> (u64, [u8; 32]) {
    CHECKPOINT.with(|c| {
        let v = c.borrow().get().clone();
        if v.len() != 40 {
            return (0, genesis_root());
        }
        let mut next = [0u8; 8];
        next.copy_from_slice(&v[..8]);
        let mut root = [0u8; 32];
        root.copy_from_slice(&v[8..]);
        (u64::from_be_bytes(next), root)
    })
}

fn store_checkpoint(next: u64, root: [u8; 32]) {
    let mut v = next.to_be_bytes().to_vec();
    v.extend_from_slice(&root);
    let _ = CHECKPOINT.with(|c| c.borrow_mut().set(v));
}

fn certified_root(idx: u64) -> Option<[u8; 32]> {
    let hex_root = CERTIFIED.with(|c| c.borrow().get(&idx))?;
    let bytes = hex::decode(&hex_root).ok()?;
    if bytes.len() != 32 {
        return None;
    }
    let mut root = [0u8; 32];
    root.copy_from_slice(&bytes);
    Some(root)
}

fn certify_entry(idx: u64, root: [u8; 32]) {
    CERTIFIED.with(|c| {
        let _ = c.borrow_mut().insert(idx, hex::encode(root));
    });
}

/// True iff the ROOT cell holds a full 32-byte root. A short/corrupt cell
/// pads with zeros in `current_root`, so it must never be trusted as-is.
fn root_cell_ok() -> bool {
    ROOT.with(|r| r.borrow().get().len() == 32)
}

/// F-17/F-40: a persisted anchor is trusted only when tied to consensus ROOT:
/// within one window every stored successor from the anchor must *recompute*
/// (not merely name stored `prev_hash`/`entry_hash` strings) step-by-step
/// from the anchor root and land exactly on the ROOT cell (zero steps:
/// anchor root == ROOT). Rewriting successor records to bridge a fork
/// anchor to the canonical ROOT hex therefore fails. A planted fork anchor
/// whose predecessor merely recomputes to its root fails this and falls
/// back to the genesis anchor in `trusted_checkpoint_anchor`.
/// F-2: the genesis anchor is ROOT-tied only when recomputing the
/// stored chain from genesis (within one bounded walk) lands exactly
/// on the ROOT cell. A self-consistent <=100-entry genesis fork whose
/// tip never reaches ROOT must not validate early entries merely
/// because they link locally — `is_valid_stored_entry` gates on this.
fn genesis_anchor_tied_to_root() -> bool {
    if !root_cell_ok() {
        return false;
    }
    let n = clean_tip_count();
    if n == 0 {
        return current_root() == genesis_root();
    }
    if n > MAX_CHAIN_WALK_PER_CALL {
        return false;
    }
    let mut root = genesis_root();
    for i in 0..n {
        let Some(e) = LOG.with(|l| l.borrow().get(&i)) else {
            return false;
        };
        if e.log_index != i {
            return false;
        }
        match recompute_entry(&e, &root) {
            Some(r) => root = r,
            None => return false,
        }
    }
    root == current_root()
}

fn anchor_tied_to_root(anchor_next: u64, anchor_root: [u8; 32]) -> bool {
    if anchor_next == 0 {
        return anchor_root == genesis_root() && genesis_anchor_tied_to_root();
    }
    if !root_cell_ok() {
        // F-29 (round-3): a short/corrupt ROOT cannot tie an anchor.
        // Predecessor-only recomputation merely proves the anchor is
        // self-consistent with one stored entry — a lagging/planted
        // fork anchor passes it without ever tying to ROOT, and
        // `trusted_checkpoint_anchor` would then certify fork windows.
        // Fail closed; reconcile repairs ROOT via its separately
        // gated walked-anchor path (`last_valid_entry`).
        return false;
    }
    let n = clean_tip_count();
    if anchor_next > n {
        return false;
    }
    if n - anchor_next > MAX_CHAIN_WALK_PER_CALL {
        // F-29/F-28: beyond one bounded walk we cannot recompute to
        // ROOT in this call, so the anchor is not ROOT-tied here.
        // It is NOT trusted on predecessor recomputation alone.
        // Writes inch the checkpoint forward (one window per call)
        // until it is within a walk of the tip / lands on ROOT.
        return false;
    }
    let mut root = anchor_root;
    for i in anchor_next..n {
        let Some(e) = LOG.with(|l| l.borrow().get(&i)) else {
            return false;
        };
        if e.log_index != i {
            return false;
        }
        match recompute_entry(&e, &root) {
            Some(r) => root = r,
            None => return false,
        }
    }
    root == current_root()
}

fn trusted_checkpoint_anchor() -> (u64, [u8; 32]) {
    let anchor = checkpoint_anchor();
    if anchor_tied_to_root(anchor.0, anchor.1) {
        anchor
    } else {
        (0, genesis_root())
    }
}

/// Advance the checkpoint over stored entries up to `up_to` (inclusive),
/// recomputing each link from the anchor root. Bounded to one
/// `MAX_SCAN_PER_CALL` window per call; repeated update calls walk the
/// checkpoint forward until it catches up with the tip. Stops (fails
/// closed) at the first missing/broken entry.
fn advance_checkpoint(up_to: u64) {
    // Start from the persisted anchor whenever its predecessor entry
    // recomputes exactly to the anchor root (genesis: zero root), at
    // any distance from the tip. Discarding a within-window untied
    // anchor for a genesis restart cycles forever after a trap
    // between the LOG insert and the ROOT write on a long log: ROOT
    // still names the orphan's predecessor, so no anchor at/below
    // the orphan tip ties to ROOT, the genesis walk stalls at
    // genesis+window, the lagging-anchor rule then inches to the
    // final window, and the next call discards it again. A
    // predecessor-verified anchor can always inch forward along the
    // stored chain; canonical trust is still gated separately via
    // `trusted_checkpoint_anchor` (ROOT-tied) and, for reconcile,
    // the ROOT-tie check in `reconcile_state`.
    // F-28: a corrupt raw anchor whose predecessor does not recompute
    // to it is discarded — walk from genesis, which repairs the cell.
    let (raw_next, raw_root) = checkpoint_anchor();
    let raw_prev_ok = if raw_next == 0 {
        raw_root == genesis_root()
    } else {
        LOG.with(|l| l.borrow().get(&(raw_next - 1))).is_some_and(|e| {
            e.log_index == raw_next - 1 && recomputed_entry_root(&e) == Some(raw_root)
        })
    };
    let (mut next, mut root) = if raw_prev_ok {
        (raw_next, raw_root)
    } else {
        (0, genesis_root())
    };
    let start = (next, root);
    // F-16: certify only walks originating at genesis or at a
    // certified predecessor (transitively genesis-walked).
    let origin_ok = next == 0 || certified_root(next - 1) == Some(root);
    let mut steps = 0u64;
    while next <= up_to && steps < MAX_SCAN_PER_CALL {
        let Some(entry) = LOG.with(|l| l.borrow().get(&next)) else {
            break;
        };
        if entry.log_index != next {
            break;
        }
        match recompute_entry(&entry, &root) {
            Some(r) => {
                if origin_ok {
                    certify_entry(next, r);
                }
                root = r;
                next = next.saturating_add(1);
                steps += 1;
            }
            None => break,
        }
    }
    // F-43: partial-window advances are stored only because every step
    // recompute-linked from the previously verified anchor (genesis
    // initially) — that is what lets repeated calls inch forward.
    // A partial/reached anchor is NOT by itself trusted to redefine
    // ROOT: `reconcile_state` separately requires the derived tip root
    // to tie to the current ROOT cell (or its immediate predecessor)
    // before overwriting ROOT, so a fork walked over a planted anchor
    // cannot become canonical through reconcile.
    if (next, root) != start {
        store_checkpoint(next, root);
    }
}

/// Inch the checkpoint toward `up_to` by at most one bounded
/// `MAX_SCAN_PER_CALL` window per call (F-42). Looping here recomputed
/// the whole log in a single `attest`/`reconcile_state`/`post_upgrade`
/// update when the anchor lagged or fell back to genesis,
/// trapping on long logs. Repeated update calls each advance one
/// further window until the anchor passes `up_to` or stops making
/// progress (broken/missing entry); callers fail closed meanwhile.
fn advance_checkpoint_toward(up_to: u64) {
    // F-7 (round-2): never early-return on `next > up_to` — a corrupt
    // anchor that overshoots the tip (or equals tip+1 with a bad root)
    // must still reach `advance_checkpoint`, which discards it to
    // genesis and re-walks. A valid anchor there is a no-op (its loop
    // body never runs and nothing is re-stored), so always delegate.
    advance_checkpoint(up_to);
}

/// Bounded validity w.r.t. a checkpoint anchor (F-10), replacing the
/// unbounded walk to genesis on production paths. `get_entry` fetches
/// a stored entry by index (production: LOG; tests: an in-memory map).
/// - `idx == 0` is not special: with a non-genesis anchor it must walk
///   successors to the anchor root like any pre-anchor entry (a
///   self-consistent forked genesis whose hash was recomputed fails),
///   and with the genesis anchor it must recompute from the zero root.
/// - `idx` before the anchor: the checkpoint previously validated the
///   chain through `idx`, so a self-valid entry is accepted when it is
///   the checkpointed tip (recomputed root equals the anchor root) or
///   links to a self-valid successor toward the anchor — O(1).
/// - `idx` at/after the anchor: recompute forward from the anchor,
///   but only within one `MAX_SCAN_PER_CALL` window; farther entries
///   fail closed until update calls advance the checkpoint past them.
fn valid_from_anchor(
    idx: u64,
    entry: &Attestation,
    anchor_next: u64,
    anchor_root: [u8; 32],
    mut get_entry: impl FnMut(u64) -> Option<Attestation>,
) -> bool {
    if !stored_entry_self_valid(idx, entry) {
        return false;
    }
    if idx < anchor_next {
        // F-14: walk every successor to the anchor and require the
        // recomputed chain to land exactly on the certified anchor
        // root — a tampered older entry paired with a tampered
        // successor cannot satisfy this (bounded to one window).
        // F-45: bound this walk to one `MAX_SCAN_PER_CALL` window like
        // every other scan. The earlier unbounded walk (F-41) let one
        // verify/attest call recompute O(log size) entries for a deep
        // entry — repeatable by anyone who knows the public end root —
        // trapping on long logs. Far-behind entries fail closed here;
        // callers that need them use bounded successor-linkage checks
        // (`chain_window`/`dedup_entry_trusted`) or chained windows.
        if anchor_next - idx > MAX_SCAN_PER_CALL {
            return false;
        }
        let Some(mut root) = recomputed_entry_root(entry) else {
            return false;
        };
        for i in (idx + 1)..anchor_next {
            let Some(succ) = get_entry(i) else {
                return false;
            };
            if succ.log_index != i {
                return false;
            }
            match recompute_entry(&succ, &root) {
                Some(r) => root = r,
                None => return false,
            }
        }
        return root == anchor_root;
    }
    // F-14: tie the anchor root to its stored predecessor entry.
    if anchor_next > 0 {
        let Some(a) = get_entry(anchor_next - 1) else {
            return false;
        };
        if a.log_index != anchor_next - 1 || recomputed_entry_root(&a) != Some(anchor_root) {
            return false;
        }
    }
    if idx - anchor_next >= MAX_SCAN_PER_CALL {
        return false;
    }
    let mut root = anchor_root;
    for i in anchor_next..idx {
        let Some(e) = get_entry(i) else {
            return false;
        };
        if e.log_index != i {
            return false;
        }
        match recompute_entry(&e, &root) {
            Some(r) => root = r,
            None => return false,
        }
    }
    recompute_entry(entry, &root).is_some()
}

/// F-40: validity is recursive — an entry is valid only if every
/// predecessor back to genesis is itself valid and linked. Checking
/// only the immediate predecessor would adopt a tip whose earlier
/// history was forked/corrupt under a self-consistent successor.
/// `get_prev` fetches the stored predecessor by index (production:
/// LOG; tests: an in-memory map), so the walk stays host-testable.
/// Test-only reference validator (F-10): production paths use the
/// bounded checkpoint anchor in `valid_from_anchor` instead.
#[cfg(test)]
fn chain_valid_to_genesis(
    idx: u64,
    entry: &Attestation,
    mut get_prev: impl FnMut(u64) -> Option<Attestation>,
) -> bool {
    if !stored_entry_self_valid(idx, entry) {
        return false;
    }
    let mut cur_idx = idx;
    let mut cur = entry.clone();
    while cur_idx > 0 {
        let Some(prev) = get_prev(cur_idx - 1) else {
            // F-18: fail closed — a missing predecessor is a gap.
            return false;
        };
        if prev.log_index != cur_idx - 1
            || !prev.entry_hash.eq_ignore_ascii_case(&cur.prev_hash)
            || !stored_entry_self_valid(cur_idx - 1, &prev)
        {
            return false;
        }
        cur_idx -= 1;
        cur = prev;
    }
    true
}

/// Bounded production validity (F-10): checkpoint-anchored, never a
/// walk to genesis, so attest/orphan/reconcile cost stays within one
/// scan window however long the log grows.
fn is_valid_stored_entry(idx: u64, entry: &Attestation) -> bool {
    // F-17: only a ROOT-tied anchor may trust entries.
    let (anchor_next, anchor_root) = trusted_checkpoint_anchor();
    // F-2: `trusted_checkpoint_anchor` falls back to genesis when the
    // persisted anchor is untied, and that fallback must never trust
    // entries without its own ROOT tie (see genesis_anchor_tied_to_root).
    if anchor_next == 0 && !genesis_anchor_tied_to_root() {
        return false;
    }
    valid_from_anchor(idx, entry, anchor_next, anchor_root, |i| {
        LOG.with(|l| l.borrow().get(&i))
    })
}

/// Last valid entry, scanning down from the tip within one bounded
/// window. A corrupt tip record (the `u64::MAX` sentinel) must not hide
/// earlier valid entries. `None` means either the log is empty / no
/// valid entry exists in the window; callers distinguish an exhaustive
/// scan (tip within one window of genesis) from an inconclusive one.
/// F-21: LOG tip skipping sentinel/corrupt records (key or value
/// `u64::MAX`), so a corrupt tip cannot poison reconcile/packing.
/// F-9: a stored record is corrupt iff it decodes to the sentinel
/// (`log_index == u64::MAX`) or its embedded index disagrees with its
/// key. `get_attestation` hides such records (returns `None`, like a
/// missing index), so this predicate backs the in-band
/// `is_corrupt_attestation` signal distinguishing corruption from absence.
fn is_corrupt_record(key: u64, entry: &Attestation) -> bool {
    key == u64::MAX || entry.log_index == u64::MAX || entry.log_index != key
}

fn log_tip() -> Option<u64> {
    LOG.with(|l| {
        l.borrow()
            .iter()
            .rev()
            .find(|(k, v)| !is_corrupt_record(*k, v))
            .map(|(k, _)| k)
    })
}

/// F-30 (canister): highest stored key, corrupt or not — unlike
/// `log_tip`, which skips corrupt records.
fn raw_log_tip() -> Option<u64> {
    LOG.with(|l| l.borrow().iter().rev().next().map(|(k, _)| k))
}

/// F-40: tip count after logically dropping a corrupt trailing suffix.
/// When the raw tip is corrupt but the last valid entry recomputes
/// exactly to ROOT, the clean tip is that valid entry (`log_tip()+1`),
/// not the raw tip — otherwise one torn tip record would block every
/// window forever. When ROOT instead names the lost corrupt entry,
/// the raw count is kept (fail closed) until a write reconciles.
fn clean_tip_count() -> u64 {
    match raw_log_tip() {
        None => 0,
        Some(raw) => {
            let raw_ok = LOG.with(|l| {
                l.borrow()
                    .get(&raw)
                    .is_some_and(|e| !is_corrupt_record(raw, &e))
            });
            if raw_ok {
                return raw.saturating_add(1);
            }
            match log_tip() {
                Some(tip) => {
                    let reconciles = root_cell_ok()
                        && LOG.with(|l| l.borrow().get(&tip)).is_some_and(|e| {
                            stored_entry_self_valid(tip, &e)
                                && recomputed_entry_root(&e) == Some(current_root())
                        });
                    if reconciles {
                        tip.saturating_add(1)
                    } else {
                        effective_count()
                    }
                }
                None => {
                    if root_cell_ok() && current_root() == genesis_root() {
                        0
                    } else {
                        effective_count()
                    }
                }
            }
        }
    }
}

/// F-30 (canister) + F-40: `end` may certify against ROOT only when it
/// is the clean tip (`clean_tip_count()`): either the raw tip record
/// is itself non-corrupt at `end-1`, or a corrupt raw suffix sits
/// beyond a last valid entry that recomputes to ROOT (logically
/// reconciled in `clean_tip_count`). An empty log is clean.
fn tip_end_is_clean(end: u64) -> bool {
    if end != clean_tip_count() {
        return false;
    }
    match raw_log_tip() {
        None => end == 0,
        Some(raw) if raw.saturating_add(1) == end => LOG.with(|l| {
            l.borrow()
                .get(&raw)
                .is_some_and(|e| !is_corrupt_record(raw, &e))
        }),
        Some(_) => true,
    }
}

/// F-40: drop corrupt LOG records beyond the last valid entry (plus
/// their CERTIFIED/DEDUP promises and any overshooting checkpoint),
/// so the next `attest` reallocates the torn tip index instead of
/// panicking inconclusive forever. Non-corrupt records are kept.
fn prune_corrupt_tail_beyond(valid_tip: Option<u64>, valid_root: [u8; 32]) {
    let keep = valid_tip.map(|t| t.saturating_add(1)).unwrap_or(0);
    // F-13: walk only the numeric-key suffix at/after `keep` (rev
    // take_while stops at the first key below it), never collect the
    // whole map — a 1M-entry log with a corrupt tip must not O(n)-collect
    // in memory on every reconcile. Cost is proportional to the pruned
    // suffix, not the log. DEDUP (below) is likewise bounded by the
    // pruned suffix: its keys are recomputed from the removed entries.
    let mut removed: Vec<Attestation> = Vec::new();
    let mut removed_indices: Vec<u64> = Vec::new();
    LOG.with(|l| {
        let keys: Vec<u64> = l
            .borrow()
            .iter()
            .rev()
            .take_while(|(k, _)| *k >= keep)
            .map(|(k, _)| *k)
            .collect();
        for k in keys {
            let entry = l.borrow().get(&k);
            if entry.as_ref().is_some_and(|e| is_corrupt_record(k, e)) {
                removed_indices.push(k);
                removed.push(entry.unwrap());
                let _ = l.borrow_mut().remove(&k);
            }
        }
    });
    CERTIFIED.with(|c| {
        let keys: Vec<u64> = c
            .borrow()
            .iter()
            .rev()
            .take_while(|(k, _)| *k >= keep)
            .map(|(k, _)| *k)
            .collect();
        for k in keys {
            let _ = c.borrow_mut().remove(&k);
        }
        // F-82: a kept non-corrupt entry at/after keep whose chain
        // linkage ran through a pruned corrupt record (e.g. e2 kept
        // while e1 pruned) must not retain certification — its
        // recomputed root from its own prev_hash would match a stale
        // cert despite the broken link. Drop certs for kept entries
        // >=keep when any corrupt record was removed, and for any
        // kept entry whose predecessor link does not recompute.
        if !removed.is_empty() {
            let kept: Vec<u64> = c.borrow().iter().map(|(k, _)| *k).filter(|k| *k >= keep).collect();
            for k in kept {
                let _ = c.borrow_mut().remove(&k);
            }
        }
    });
    // F-43: delete DEDUP promises by the packed index of the records
    // actually removed, not by a key recomputed from the removed
    // record: a torn record decodes to the placeholder sentinel, whose
    // recomputed key misses the original key, leaving a stale promise
    // that makes every resubmission fail revalidation as Transient
    // forever. Scanning DEDUP is O(total distinct entries) but runs
    // only when a corrupt suffix was actually pruned; kept entries'
    // promises (indices not in removed_indices) survive.
    if !removed_indices.is_empty() {
        DEDUP.with(|d| {
            let keys: Vec<String> = d
                .borrow()
                .iter()
                .filter(|(_, v)| removed_indices.contains(&dedup_log_index(*v)))
                .map(|(k, _)| k.clone())
                .collect();
            for k in keys {
                let _ = d.borrow_mut().remove(&k);
            }
        });
    }
    if checkpoint_anchor().0 > keep {
        store_checkpoint(keep, valid_root);
    }
}

fn last_valid_entry() -> Option<(u64, Attestation)> {
    let tip = log_tip()?;
    // F-10/F-47: advance the checkpoint all the way toward the tip in
    // bounded windows so the scan below validates against the anchor,
    // not genesis, however far the anchor lagged.
    advance_checkpoint_toward(tip);
    // Long-log orphan recovery: after a trap between LOG and ROOT,
    // the walked anchor ends at the orphan tip but does not tie to
    // the lagging ROOT cell, so `trusted_checkpoint_anchor` falls
    // back to genesis and no candidate validates. Accept the walked
    // anchor here only — its predecessor recomputes to its root, and
    // `advance_checkpoint_toward` recomputed every step to it — while
    // `reconcile_state` separately gates writing COUNT/ROOT on the
    // derived tip tying to ROOT (equal, extending it by one via
    // prev_hash, or a corrupt ROOT cell).
    let (raw_next, raw_root) = checkpoint_anchor();
    let walked_ok = raw_next > 0
        && LOG.with(|l| l.borrow().get(&(raw_next - 1))).is_some_and(|e| {
            e.log_index == raw_next - 1 && recomputed_entry_root(&e) == Some(raw_root)
        });
    let valid_for_reconcile = |idx: u64, e: &Attestation| {
        is_valid_stored_entry(idx, e)
            || (walked_ok
                && valid_from_anchor(idx, e, raw_next, raw_root, |i| {
                    LOG.with(|l| l.borrow().get(&i))
                }))
    };
    // Bounded fast path: persisted COUNT/ROOT already agreeing with a
    // self-valid tip needs no further validation.
    if let Some(tip_entry) = LOG.with(|l| l.borrow().get(&tip)) {
        if stored_entry_self_valid(tip, &tip_entry)
            && valid_for_reconcile(tip, &tip_entry)
            && COUNT.with(|c| *c.borrow().get()) == tip.saturating_add(1)
            && recomputed_entry_root(&tip_entry) == Some(current_root())
        {
            return Some((tip, tip_entry));
        }
    }
    // Bounded slow path (trap recovery for inconsistent state only):
    // at most `MAX_SCAN_PER_CALL` candidates, each validated against
    // the checkpoint anchor in O(1)/window time — never O(n^2), never
    // a walk to genesis.
    let mut idx = tip;
    for _ in 0..MAX_SCAN_PER_CALL {
        if let Some(e) = LOG.with(|l| l.borrow().get(&idx)) {
            if valid_for_reconcile(idx, &e) {
                return Some((idx, e));
            }
        }
        if idx == 0 {
            break;
        }
        idx -= 1;
    }
    None
}

/// COUNT/ROOT derived from the last valid entry; the genesis reset
/// applies only to a truly empty log (no valid entry at all).
fn reconcile_target(
    last_valid: Option<&(u64, Attestation)>,
    current: [u8; 32],
) -> (u64, [u8; 32]) {
    match last_valid {
        Some((idx, entry)) => {
            // F-9: derive ROOT from the recomputed chain hash, never the
            // stored entry_hash alone (bogus stored hash keeps `current`).
            let root = recomputed_entry_root(entry).unwrap_or(current);
            (idx.saturating_add(1), root)
        }
        None => (0, genesis_root()),
    }
}

fn reconcile_state() -> Option<(u64, Attestation)> {
    // F-10: `last_valid_entry` is window-bounded and checkpoint-anchored.
    // An exhaustive scan (empty log, or tip within one window of genesis
    // with no valid entry) legitimately reconciles to genesis; an
    // inconclusive scan (no valid entry in the tip window of a longer
    // log) leaves COUNT/ROOT untouched rather than resetting them from
    // an unbounded walk — the next calls advance the checkpoint and
    // retry, and `attest` fails closed on a broken predecessor.
    let tip = log_tip();
    let last_valid = last_valid_entry();
    let exhaustive = tip.is_none() || tip.is_some_and(|t| t < MAX_SCAN_PER_CALL);
    if last_valid.is_none() && !exhaustive {
        return None;
    }
    // F-43: never let a checkpoint-walked fork redefine ROOT. Trap
    // recovery writes ROOT immediately after LOG and COUNT after
    // ROOT, so a legitimate derived tip either recomputes to the
    // current ROOT, extends it by one entry (prev_hash == ROOT), or
    // the ROOT cell itself is short/corrupt (len != 32). Anything
    // else is inconclusive: leave COUNT/ROOT untouched, fail closed.
    // F-31/F-13: an all-corrupt log has no valid predecessor to prove
    // a rewind against, so it fails closed (attest panics inconclusive)
    // instead of pruning to genesis and reallocating index 0.
    if last_valid.is_none() && raw_log_tip().is_some() {
        return None;
    }
    // F-40/F-32: a corrupt suffix beyond the last valid entry is
    // prunable ONLY under an independent ROOT tie (below): the valid
    // tip already recomputes to ROOT (the torn record never committed)
    // or passes the certified corrupt-ROOT repair. A checkpoint-walked
    // fork tip plus a corrupt tail must never redefine ROOT.
    let corrupt_tail = matches!(&last_valid, Some((i, _)) if tip == Some(*i))
        && raw_log_tip().is_some_and(|r| tip != Some(r));
    if let Some((idx, entry)) = &last_valid {
        let cur = current_root();
        let root_cell_ok = ROOT.with(|r| r.borrow().get().len() == 32);
        let derived = recomputed_entry_root(entry);
        // F-15: a one-entry extension of ROOT counts only when the
        // stored predecessor itself recomputes to the current ROOT
        // (genesis for idx 0) — prev_hash naming ROOT alone is a
        // planted fork tip's cheapest forgery.
        let pred_ok = if *idx == 0 {
            cur == genesis_root()
        } else {
            LOG.with(|l| l.borrow().get(&(*idx - 1)))
                .and_then(|p| recomputed_entry_root(&p))
                == Some(cur)
        };
        let tied = root_cell_ok
            && (derived == Some(cur)
                || (pred_ok
                    && entry.prev_hash.eq_ignore_ascii_case(&hex::encode(cur))));
        // Corrupt ROOT: repair only from a certified tip whose
        // certified root equals the derived root and at which the
        // checkpoint anchor sits (genesis/trusted-walked across
        // bounded calls), never from a merely predecessor-linked
        // walked anchor.
        let corrupt_repair = !root_cell_ok
            && derived.is_some()
            && certified_root(*idx) == derived
            && checkpoint_anchor() == (*idx + 1, derived.unwrap());
        // F-32: no corrupt_tail waiver — pruning below is reached only
        // past this gate, i.e. under the ROOT tie or certified repair.
        if !tied && !corrupt_repair {
            return None;
        }
    }
    if corrupt_tail {
        let root = last_valid
            .as_ref()
            .and_then(|(_, e)| recomputed_entry_root(e))
            .unwrap_or(genesis_root());
        prune_corrupt_tail_beyond(last_valid.as_ref().map(|(i, _)| *i), root);
    }
    let (want_count, want_root) = reconcile_target(last_valid.as_ref(), current_root());
    if COUNT.with(|c| *c.borrow().get()) != want_count {
        COUNT.with(|c| {
            c.borrow_mut().set(want_count).expect("reconcile count");
        });
    }
    if current_root() != want_root {
        let _ = ROOT.with(|r| r.borrow_mut().set(want_root.to_vec()));
    }
    last_valid
}

/// F-4: a dedup hit may be re-acked only when the stored entry is
/// tied to consensus state: valid against the persisted checkpoint
/// anchor, or within one window of the effective tip with its
/// successor chain recomputing exactly to the ROOT cell. Self-validity
/// alone (recompute from its own `prev_hash`) is never sufficient —
/// a tampered-but-self-consistent entry would otherwise be acked and
/// dropped by the outbox while later verify fails.
fn dedup_entry_trusted(idx: u64, entry: &Attestation) -> bool {
    // F-16: never trust against a padded short/corrupt ROOT cell.
    if !root_cell_ok() {
        return false;
    }
    // F-46: O(1) certified fast path. Certifications are written only by
    // the attest append (predecessor validated vs trusted anchor/ROOT)
    // and by genesis/certified-origin checkpoint walks, so a recomputed
    // root matching the certification, plus the immediate successor's
    // prev_hash link (or ROOT at the tip), trusts this entry without
    // the O(window) successor walk below — repeated idempotent
    // resubmissions near the tip no longer burn a full window of
    // SHA-256 recomputation per call. A certification mismatch fails
    // closed immediately; no certification falls through to the walks.
    if stored_entry_self_valid(idx, entry) {
        if let Some(cert) = certified_root(idx) {
            if recomputed_entry_root(entry) != Some(cert) {
                return false;
            }
            let n = effective_count();
            if idx.saturating_add(1) < n {
                // F-77/F-82: successor must recompute from this root to
                // its own certification (not merely name prev_hash),
                // and predecessor linkage must hold — a recertified
                // pair / prune-broken link fails closed here.
                let rec2 = recomputed_entry_root(entry);
                let pred_ok = if idx == 0 {
                    entry.prev_hash.eq_ignore_ascii_case(&hex::encode(genesis_root()))
                } else {
                    get_attestation(idx - 1).is_some_and(|p| {
                        p.log_index == idx - 1
                            && p.entry_hash.eq_ignore_ascii_case(&entry.prev_hash)
                    })
                };
                // F-45: certification alone never trusts a non-tip
                // entry — advance_checkpoint certifies any
                // self-consistent fork prefix from genesis, including
                // prefixes trusted_checkpoint_anchor rejects as
                // untied to ROOT. Require a ROOT-tied trusted anchor
                // covering idx (mirroring chain_certified); otherwise
                // fall through to the successor-walk-to-ROOT paths.
                if trusted_checkpoint_anchor().0 > idx {
                return pred_ok && rec2.is_some_and(|r| {
                    get_attestation(idx + 1).is_some_and(|s| {
                        s.log_index == idx + 1
                            && s.prev_hash.eq_ignore_ascii_case(&entry.entry_hash)
                            && recompute_entry(&s, &r)
                                .is_some_and(|sr| certified_root(idx + 1) == Some(sr))
                    })
                });
                }
            }
            if idx.saturating_add(1) == n && cert == current_root() {
                return true;
            }
        }
    }
    // F-25: a genesis-anchor fallback alone never acks (genesis self-validity
    // is tautological); only a non-genesis ROOT-tied anchor, or the
    // successor-walk to ROOT below, may trust this entry.
    if trusted_checkpoint_anchor().0 > 0 && is_valid_stored_entry(idx, entry) {
        return true;
    }
    // F-1/F-3 (round-2): checkpoint-covered deep dedup. An entry far
    // behind the anchor (>1 window from anchor and tip) cannot be
    // successor-walked in one call, yet trapping its idempotent
    // resubmission permanently breaks outbox at-least-once retry.
    // Accept it O(1) when self-valid and covered by a ROOT-tied /
    // predecessor-tied anchor: last-covered entry must recompute to
    // the anchor root, earlier ones must link to a self-valid stored
    // successor (a single-entry tamper breaks that link).
    let (anchor_next, anchor_root) = trusted_checkpoint_anchor();
    if anchor_next > 0 && idx < anchor_next && stored_entry_self_valid(idx, entry) {
        // F-16: per-entry certification (persisted at write/checkpoint
        // time) trusts a deep checkpoint-covered entry O(1) under the
        // ROOT-tied anchor above; a tampered entry mismatches its
        // certification and is rejected without an unbounded walk.
        if let Some(cert) = certified_root(idx) {
            return recomputed_entry_root(entry) == Some(cert);
        }
        // F-18: walk every successor to the anchor root (within the
        // walk budget). A one-step successor-link check acked a
        // self-consistent entry+successor pair tamper whose recomputed
        // roots never land on the anchor; the full walk rejects it at
        // the first canonical successor after the pair.
        if anchor_next - idx <= MAX_CHAIN_WALK_PER_CALL {
            let Some(mut root) = recomputed_entry_root(entry) else {
                return false;
            };
            let mut ok = true;
            for i in (idx + 1)..anchor_next {
                let Some(succ) = get_attestation(i) else {
                    ok = false;
                    break;
                };
                if succ.log_index != i {
                    ok = false;
                    break;
                }
                match recompute_entry(&succ, &root) {
                    Some(r) => root = r,
                    None => {
                        ok = false;
                        break;
                    }
                }
            }
            return ok && root == anchor_root;
        }
    }
    // Tip entry ties directly to ROOT regardless of anchor distance.
    if root_cell_ok() && stored_entry_self_valid(idx, entry) {
        let n = effective_count();
        if idx.checked_add(1) == Some(n) && recomputed_entry_root(entry) == Some(current_root()) {
            return true;
        }
    }
    let n = effective_count();
    if idx >= n || n - idx > MAX_SCAN_PER_CALL {
        return false;
    }
    let Some(mut root) = recomputed_entry_root(entry) else {
        return false;
    };
    for i in (idx + 1)..n {
        let Some(succ) = get_attestation(i) else {
            return false;
        };
        if succ.log_index != i {
            return false;
        }
        match recompute_entry(&succ, &root) {
            Some(r) => root = r,
            None => return false,
        }
    }
    root == current_root()
}

#[ic_cdk::post_upgrade]
fn post_upgrade() {
    reconcile_state();
    publish_root();
}

/// Append one attestation. Returns the log index assigned.
/// Authorization: the transport caller must be `reviewer_principal` itself
/// (no controller bypass, F-35); anything else traps,
/// so no principal can forge another reviewer's attestation. Malformed or
/// oversized input likewise traps before any write. An identical
/// resubmission returns the original log index (idempotency).
#[ic_cdk::update]
pub fn attest(input: AttestationInput) -> Result<u64, AttestError> {
    attest_with_caller_result(input, &ic_cdk::caller().to_text(), ic_cdk::api::time())
}

/// Host-test wrapper (F-45): preserves the historical trap-with-message
/// surface for unit tests; the candid entrypoint returns `AttestError`.
fn attest_with_caller(input: AttestationInput, caller: &str, ts: u64) -> u64 {
    attest_with_caller_result(input, caller, ts)
        .unwrap_or_else(|e| panic!("{}", attest_error_message(&e)))
}

/// The actual `attest` update path (allowlist gate, dedup/orphan healing,
/// quota/global caps, checkpoint advance), with caller and timestamp
/// injected so host tests drive it end-to-end against the stable
/// structures (F-26) instead of only testing pure helpers.
fn attest_with_caller_result(mut input: AttestationInput, attested_by_text: &str, timestamp: u64) -> Result<u64, AttestError> {
    // F-18: canonicalize once so allowlist/dedup/quota keys all agree.
    let attested_by = canonical_principal(attested_by_text);
    // F-31 (round-3): canonicalize the reviewer before validation and
    // authorization, so validate/dedup/allowlist/hash all see the one
    // stored spelling (no raw-variant validation then overwrite).
    input.reviewer_principal = canonical_principal(&input.reviewer_principal);
    // F-35: no controller bypass. A controller compromise must not be able
    // to forge `reviewer_principal=victim`; only the reviewer itself attests.
    if !is_authorized_caller(&attested_by, &input.reviewer_principal) {
        return Err(AttestError::CallerMismatch);
    }
    if let Err(e) = validate_input(&input) {
        return Err(AttestError::InvalidInput(e));
    }
    normalize_input(&mut input);
    // F-39: attested_by is part of the key, so a dedup hit can never mask
    // a different submitter for the same verdict.
    let key = dedup_key(&input, &attested_by);
    // F-97: the allowlist gate precedes the dedup return, so a reviewer
    // delisted after submitting cannot keep probing/publishing via
    // idempotent resubmissions.
    // F-71/F-77: controller-managed allowlist gate (fail-closed: empty
    // admits nobody) and a hard global cap, so free-to-mint principals
    // cannot exhaust storage/cycles one quota at a time.
    let (allowlist_empty, is_listed) = ALLOWLIST.with(|a| {
        let a = a.borrow();
        (a.len() == 0, a.get(&attested_by).unwrap_or(false))
    });
    if !attest_gate_allows(allowlist_empty, is_listed) {
        return Err(AttestError::NotAllowlisted);
    }
    if let Some(packed) = DEDUP.with(|d| d.borrow().get(&key)) {
        let dedup_idx = dedup_log_index(packed);
        // F-27: reconcile first so a trap after LOG/ROOT but before COUNT
        // does not leave count/log_root/find_by_pr/verify inconsistent
        // on this dedup-hit retry path.
        let _ = reconcile_state();
        // F-8: revalidate the stored entry at the packed index before
        // acking it — it must still exist, match this dedup key, and be
        // valid against the checkpoint anchor. If reconcile re-derived
        // COUNT/ROOT from an earlier entry because this one was
        // overwritten/corrupt, trap instead of acking a stale index
        // whose get_attestation/verify will not match this verdict.
        let stored = get_attestation(dedup_idx);
        match &stored {
            Some(entry)
                if entry.log_index == dedup_idx
                    && entry_matches_dedup_key(entry, &key)
                    && dedup_entry_trusted(dedup_idx, entry) => {}
            _ => {
                return Err(AttestError::Transient(format!(
                    "attest: dedup entry {dedup_idx} failed revalidation; refusing to ack stale index"
                )))
            }
        }
        // F-9: heal a trap between the DEDUP promise and the
        // REVIEWER_COUNTS increment, accounting for this trapped entry
        // itself (see healed_reviewer_count), then mark it COUNTED so
        // later retries do not heal again.
        let current = REVIEWER_COUNTS.with(|m| m.borrow().get(&attested_by).unwrap_or(0));
        let healed = healed_reviewer_count(current, packed);
        // F-69: guard the COUNTED rewrite (and the heal insert before
        // it) against a corrupt/legacy reviewer total at/near 2^31 —
        // `dedup_packed_value` asserts packability and would trap on
        // every retry after the healed count persisted. Return the
        // structured Transient rejection (F-33) before any write.
        let will_rewrite = !dedup_is_counted(packed) && dedup_counted_total(packed) > 0;
        if will_rewrite && !dedup_packable(dedup_idx, healed) {
            return Err(AttestError::Transient(format!(
                "attest: healed reviewer total {healed} overflows dedup packing; refusing heal"
            )));
        }
        if healed != current {
            REVIEWER_COUNTS.with(|m| {
                m.borrow_mut()
                    .insert(attested_by.clone(), healed)
                    .expect("persist reviewer count");
            });
        }
        if !dedup_is_counted(packed) && dedup_counted_total(packed) > 0 {
            DEDUP.with(|d| {
                d.borrow_mut()
                    .insert(key.clone(), dedup_packed_value(dedup_idx, healed))
                    .expect("persist dedup index");
            });
        }
        publish_root();
        return Ok(dedup_idx);
    }
    // F-116 follow-up: a prior attempt may have trapped after LOG/ROOT/
    // COUNT but before DEDUP/REVIEWER_COUNTS, leaving an orphaned tip
    // entry this retry cannot dedup-hit. Adopt it (healing DEDUP and
    // the reviewer quota, neither of which ran for the orphan) instead
    // of appending the identical verdict again.
    let reconciled = reconcile_state();
    if let Some(orphan_idx) = orphan_index(&key) {
        let orphan_reviewer_count =
            REVIEWER_COUNTS.with(|m| m.borrow().get(&attested_by).unwrap_or(0));
        // F-38: adoption increments the reviewer count, so it must not
        // push a reviewer already at the cap past MAX.
        if !orphan_adoption_allowed(orphan_reviewer_count) {
            return Err(AttestError::QuotaExceeded);
        }
        // F-33: fail visibly here, before any write, when the orphan
        // index or the post-increment total cannot pack into the dedup
        // value (corrupt/legacy REVIEWER_COUNTS near 2^31, planted
        // index near 2^32) instead of trapping on every retry.
        if !orphan_adoption_packable(orphan_idx, orphan_reviewer_count) {
            return Err(AttestError::Transient(format!(
                "attest: orphan index {orphan_idx} or reviewer total overflows dedup packing; refusing adoption"
            )));
        }
        DEDUP.with(|d| {
            d.borrow_mut()
                .insert(key.clone(), dedup_promise_value(orphan_idx, orphan_reviewer_count + 1))
                .expect("persist dedup index");
        });
        REVIEWER_COUNTS.with(|m| {
            m.borrow_mut()
                .insert(attested_by.clone(), orphan_reviewer_count + 1)
                .expect("persist reviewer count");
        });
        DEDUP.with(|d| {
            d.borrow_mut()
                .insert(key, dedup_packed_value(orphan_idx, orphan_reviewer_count + 1))
                .expect("persist dedup index");
        });
        if let Some(e) = get_attestation(orphan_idx) {
            if let Some(r) = recomputed_entry_root(&e) {
                certify_entry(orphan_idx, r);
            }
        }
        publish_root();
        return Ok(orphan_idx);
    }
    // F-13/F-31: fail closed before quota/cap when reconcile was
    // inconclusive; cap/index derive from the reconciled tip below,
    // never raw COUNT/effective_count (a corrupt-inflated COUNT or
    // corrupt raw tip must not skip indices or falsely trip the cap).
    let log_nonempty = LOG.with(|l| !l.borrow().is_empty());
    let inconclusive = match log_tip() {
        // F-2 (round-2): a corrupt raw tip beyond the last valid entry
        // is inconclusive too — never allocate its index (overwriting
        // the corrupt record / its evidence).
        Some(tip) => {
            raw_log_tip() != Some(tip)
                || !matches!(reconciled.as_ref(), Some((i, _)) if *i == tip)
        }
        None => log_nonempty,
    };
    if inconclusive {
        return Err(AttestError::Transient(
            "attest: log reconcile inconclusive; refusing to append".to_string(),
        ));
    }
    // F-31: cap against the next index (reconciled tip + 1, or 0 on an
    // empty log), not `effective_count()` which counts a corrupt raw tip.
    let next_index = log_tip().map(|t| t.saturating_add(1)).unwrap_or(0);
    if global_cap_exceeded(next_index) {
        return Err(AttestError::GlobalCapExceeded);
    }
    // F-62: per-reviewer quota on distinct entries, checked after the
    // dedup hit above so idempotent retries never trip it.
    let reviewer_count = REVIEWER_COUNTS.with(|m| m.borrow().get(&attested_by).unwrap_or(0));
    if quota_exceeded(reviewer_count) {
        return Err(AttestError::QuotaExceeded);
    }
    // F-116: never reuse an index a surviving LOG entry already occupies
    // (a trap after the LOG insert but before COUNT would otherwise let
    // the next attest overwrite it). The anchor is the recomputed
    // predecessor root when available, else the persisted ROOT.
    let tip_index = log_tip();
    let log_index = match tip_index {
        // F-31: next index is exactly reconciled tip + 1. Raw tip ==
        // valid tip here (inconclusive check above), so no corrupt key
        // is reused; a corrupt-inflated COUNT is ignored (the COUNT
        // write below repairs it to log_index+1) instead of leaving
        // gap indices that permanently break chain walks.
        Some(tip) if reconciled.as_ref().is_some_and(|(i, _)| *i == tip) => tip.saturating_add(1),
        // F-20: tip exists but reconcile is inconclusive/mismatched —
        // fail closed (already trapped above; kept as defense).
        Some(tip) => {
            return Err(AttestError::Transient(format!(
                "attest: predecessor chain broken or reconcile inconclusive at tip {tip}; refusing to append"
            )))
        }
        // Empty LOG (inconclusive check passed): start at genesis,
        // ignoring any corrupt-inflated COUNT cell.
        None => 0,
    };
    // F-21: reject before any write if the index would wrap dedup packing.
    if !dedup_packable(log_index, reviewer_count.saturating_add(1)) {
        return Err(AttestError::Transient(format!(
            "attest: log index {log_index} overflows dedup packing"
        )));
    }
    let prev_root = if log_index == 0 {
        genesis_root()
    } else {
        // F-39/F-45: refuse (structured transient error) on a broken
        // predecessor instead of forking from ROOT.
        match prev_root_for(log_index, true) {
            Some(r) => r,
            None => {
                return Err(AttestError::Transient(format!(
                    "attest: predecessor chain broken at index {log_index}; refusing to append an unverifiable entry"
                )))
            }
        }
    };
    let prev_hash = hex::encode(prev_root);
    let entry_hash = chain_hash(&prev_root, &prev_hash, log_index, &input, timestamp, &attested_by);
    let record = Attestation::from_input(
        &input,
        log_index,
        timestamp,
        attested_by.clone(),
        prev_hash,
        hex::encode(entry_hash),
    );
    if record.to_bytes().len() > MAX_RECORD_BYTES as usize {
        return Err(AttestError::InvalidInput(format!(
            "attest: encoded record exceeds {MAX_RECORD_BYTES} bytes"
        )));
    }
    LOG.with(|l| {
        l.borrow_mut()
            .insert(log_index, record)
            .expect("persist attestation");
    });
    ROOT.with(|r| {
        r.borrow_mut()
            .set(entry_hash.to_vec())
            .expect("persist chain root");
    });
    COUNT.with(|c| {
        c.borrow_mut()
            .set(log_index + 1)
            .expect("persist log count");
    });
    // DEDUP promise (uncounted, with the post-increment reviewer total)
    // precedes the REVIEWER_COUNTS increment so a trap between them is
    // healable above (F-9); the COUNTED rewrite after the increment
    // makes later retries no-ops.
    DEDUP.with(|d| {
        d.borrow_mut()
            .insert(key.clone(), dedup_promise_value(log_index, reviewer_count + 1))
            .expect("persist dedup index");
    });
    REVIEWER_COUNTS.with(|m| {
        m.borrow_mut()
            .insert(attested_by.clone(), reviewer_count + 1)
            .expect("persist reviewer count");
    });
    DEDUP.with(|d| {
        d.borrow_mut()
            .insert(key, dedup_packed_value(log_index, reviewer_count + 1))
            .expect("persist dedup index");
    });
    // F-16: persist per-entry certification at write time (the
    // predecessor was validated above via trusted anchor/ROOT tie).
    certify_entry(log_index, entry_hash);
    // F-10: opportunistically advance the checkpoint over the new tip
    // (bounded window; usually one step when already caught up).
    advance_checkpoint(log_index);
    // Publish the chain root as certified data so certified reads can verify
    // the log's tip without trusting a single replica.
    publish_root();
    Ok(log_index)
}

/// F-18: app-level controllers come ONLY from the explicit init
/// argument. During canister init `ic_cdk::caller()` is the management
/// canister (`aaaaa-aa`), not the installing deployer, and no user
/// identity can authenticate as `aaaaa-aa` — seeding from the caller
/// left a fresh install with an unusable controller. The management
/// canister and anonymous are likewise rejected as unusable seeds.
/// A `canister_status` query answer must never confer authority (F-16).
fn derive_init_controllers(explicit: &[Principal]) -> Result<Vec<String>, String> {
    if explicit.is_empty() {
        return Err("init: at least one controller principal is required".to_string());
    }
    let management = Principal::from_text("aaaaa-aa").expect("management principal");
    let mut out: Vec<String> = Vec::new();
    for p in explicit {
        if *p == Principal::anonymous() || *p == management {
            return Err(format!(
                "init: controller {p} is anonymous or the management canister and can never authenticate"
            ));
        }
        let text = p.to_text();
        if !out.contains(&text) {
            out.push(text);
        }
    }
    Ok(out)
}

#[ic_cdk::init]
fn init(controllers: Vec<Principal>) {
    // F-18: trap (fail the install) rather than brick it silently when
    // no usable controller was supplied: install with
    // `--argument '(vec principal "<controller>")'`. There is no
    // first-caller claim path: the first stranger must not seize the
    // allowlist on a controller-less install.
    let controllers = derive_init_controllers(&controllers)
        .unwrap_or_else(|e| panic!("{e}"));
    for c in controllers {
        CONTROLLERS.with(|m| {
            let _ = m.borrow_mut().insert(c, true);
        });
    }
}

/// F-16: controller gate — caller must be an authenticated
/// (non-anonymous, parseable) principal AND on the stored list.
pub fn controller_gate_allows(caller: &str, is_listed: bool) -> bool {
    // F-4: reject the management canister (`aaaaa-aa`) too — init and
    // set_controller refuse it, and the gate itself must fail closed
    // even if it were ever inserted by corruption/migration.
    let management = Principal::from_text("aaaaa-aa").expect("management principal");
    match Principal::from_text(caller) {
        Ok(p) => p != Principal::anonymous() && p != management && is_listed,
        Err(_) => false,
    }
}

fn is_controller_caller(caller: &str) -> bool {
    // F-11 (round-2): gate on the canonical spelling (the same form
    // the lookup used), so a variant spelling of a listed controller
    // is not rejected by re-parsing the raw input.
    let canonical = canonical_principal(caller);
    let is_listed = CONTROLLERS.with(|m| m.borrow().get(&canonical).unwrap_or(false));
    controller_gate_allows(&canonical, is_listed)
}

/// F-71/F-16: controller-only allowlist management. `allowed=true` lists
/// the reviewer (activating the gate for everyone else); `false` delists.
#[ic_cdk::update]
pub fn set_reviewer_allowed(
    reviewer_principal: String,
    allowed: bool,
) -> Result<bool, String> {
    set_reviewer_allowed_as(&ic_cdk::caller().to_text(), &reviewer_principal, allowed)
}

/// Caller-injected core of `set_reviewer_allowed` for host tests (F-26);
/// error strings are the exact panic messages the update entry traps with.
fn set_reviewer_allowed_as(caller: &str, reviewer_principal: &str, allowed: bool) -> Result<bool, String> {
    if !is_controller_caller(caller) {
        return Err("set_reviewer_allowed: caller is not a canister controller".to_string());
    }
    let principal = canonical_principal(reviewer_principal);
    // F-27: mirror `derive_init_controllers`/`set_controller_as` — the
    // management canister (`aaaaa-aa`) can never authenticate, so listing
    // it would create a dead allowlist entry (`is_reviewer_allowed` true,
    // no authenticable caller). Reject on both allow and delist paths.
    let management = Principal::from_text("aaaaa-aa").expect("management principal");
    match Principal::from_text(&principal) {
        Ok(p) if p != Principal::anonymous() && p != management => {}
        _ => return Err("set_reviewer_allowed: invalid reviewer principal".to_string()),
    }
    ALLOWLIST.with(|a| {
        let mut a = a.borrow_mut();
        if allowed {
            a.insert(principal, true).expect("persist allowlist");
        } else {
            a.remove(&principal);
        }
    });
    Ok(true)
}

/// F-17: the last controller can never be removed, so rotation can
/// never brick allowlist management.
fn can_remove_controller(listed_count: u64) -> bool {
    listed_count > 1
}

/// F-17: controller rotation. A controller may add/remove other
/// controllers; removing the last listed controller is refused, so a
/// compromised or lost deployer key is rotatable and the canister can
/// never be left with nobody able to manage the allowlist.
#[ic_cdk::update]
pub fn set_controller(
    controller_principal: String,
    allowed: bool,
) -> Result<bool, String> {
    set_controller_as(&ic_cdk::caller().to_text(), &controller_principal, allowed)
}

fn controller_listed_count() -> u64 {
    CONTROLLERS.with(|m| m.borrow().iter().filter(|(_, v)| *v).count() as u64)
}

fn set_controller_as(caller: &str, controller_principal: &str, allowed: bool) -> Result<bool, String> {
    // F-5: authorize the caller before validating the target principal,
    // mirroring `set_reviewer_allowed_as`, so non-controllers get no
    // validation oracle for arbitrary principal strings.
    if !is_controller_caller(caller) {
        // F-26: no claim path, even on an empty list. An install with
        // no seeded controller (anonymous deployer) stays bricked /
        // redeployable; the first stranger must not become controller.
        return Err("set_controller: caller is not a canister controller".to_string());
    }
    let principal = canonical_principal(controller_principal);
    // F-41: mirror `derive_init_controllers` — the management canister
    // (`aaaaa-aa`) can never authenticate as a user identity, so it must
    // not be installable as an app-level controller either.
    let management = Principal::from_text("aaaaa-aa").expect("management principal");
    match Principal::from_text(&principal) {
        Ok(p) if p != Principal::anonymous() && p != management => {}
        _ => return Err("set_controller: invalid controller principal".to_string()),
    }
    CONTROLLERS.with(|m| {
        let mut m = m.borrow_mut();
        if allowed {
            m.insert(principal, true).expect("persist controller");
        } else if m.get(&principal).unwrap_or(false) {
            let listed = m.iter().filter(|(_, v)| *v).count() as u64;
            if !can_remove_controller(listed) {
                return Err("set_controller: cannot remove the last controller".to_string());
            }
            m.remove(&principal);
        }
        Ok(true)
    })
}

/// F-71/F-77: effective gate decision for `reviewer_principal` (fail-
/// closed: an empty allowlist admits nobody; see `attest_gate_allows`).
#[ic_cdk::query]
pub fn is_reviewer_allowed(reviewer_principal: String) -> bool {
    let principal = canonical_principal(&reviewer_principal);
    ALLOWLIST.with(|a| {
        let a = a.borrow();
        attest_gate_allows(a.len() == 0, a.get(&principal).unwrap_or(false))
    })
}

#[ic_cdk::query]
pub fn get_attestation(log_index: u64) -> Option<Attestation> {
    // F-100: never surface the corrupt-record sentinel (log_index=MAX)
    // as if it were a real entry at the requested index.
    LOG.with(|l| l.borrow().get(&log_index))
        .filter(|a| !is_corrupt_record(log_index, a))
}

/// F-9: in-band corruption signal. True iff a record is stored at
/// `log_index` but decodes corrupt (sentinel / index mismatch), so
/// clients can distinguish a corrupt index — whose verify windows
/// fail closed forever — from a merely absent one. Missing index: false.
#[ic_cdk::query]
pub fn is_corrupt_attestation(log_index: u64) -> bool {
    LOG.with(|l| {
        l.borrow()
            .get(&log_index)
            .is_some_and(|a| is_corrupt_record(log_index, &a))
    })
}

/// F-90/F-96: the submitting identity must be the named reviewer.
fn binding_ok(a: &Attestation) -> bool {
    // F-51: exact stored-spelling binding. The write path stores both
    // fields in canonical `to_text()` form, so a legacy entry whose
    // spellings differ only in case/dashes (or are non-canonical at
    // all) is NOT bound — canonical-equality here let variant-spelling
    // legacy entries verify inconsistently with the write path.
    a.attested_by == a.reviewer_principal
        && a.attested_by == canonical_principal(&a.attested_by)
}

/// Bounded scan of the most recent `MAX_SCAN_PER_CALL` entries.
#[ic_cdk::query]
pub fn find_by_pr(repo: String, pr: u64) -> Vec<Attestation> {
    let start = effective_count().saturating_sub(MAX_SCAN_PER_CALL);
    find_by_pr_page(repo, pr, start, MAX_SCAN_PER_CALL)
}

/// F-45/F-32: COUNT can lag LOG after a trap between the LOG insert
/// and the COUNT write (ROOT is written before COUNT, so it may already
/// name the orphan). Queries cannot reconcile (no mutation), so scans
/// bound by the LOG tip instead — an orphan tip stays visible here (and
/// via `get_attestation`) until the next update reconciles COUNT. The
/// verify paths bound by this same effective tip (not the lagging COUNT
/// cell), and `chain_snapshot().0 > count()` is the query-visible signal
/// that the tip is not yet reconciled; an orphan whose ROOT write also
/// trapped still fails verify closed until reconcile lands ROOT.
fn effective_count() -> u64 {
    // F-2 (round-2): bound by the RAW tip, not `log_tip` (which skips
    // corrupt records) — hiding a corrupt tip key would let scans /
    // snapshot report a shorter log and attest reuse its index.
    // F-40 (round-4): bound query/scan/verify paths by the raw LOG
    // tip alone, never `max(count(), raw+1)`. A torn/corrupt-inflated
    // COUNT (>100 above the real tip) previously made `find_by_pr`
    // start past all real entries and `chain_snapshot` report a
    // phantom count; the attest path already ignores inflated COUNT.
    raw_log_tip().map(|t| t.saturating_add(1)).unwrap_or(0)
}

/// Bounded window scan: at most `MAX_SCAN_PER_CALL` entries starting at
/// `from_index` (limit is clamped), so lookup cost stays within instruction
/// limits however long the log grows. Walk windows to cover full history.
#[ic_cdk::query]
pub fn find_by_pr_page(repo: String, pr: u64, from_index: u64, limit: u64) -> Vec<Attestation> {
    let n = effective_count();
    let start = from_index.min(n);
    let end = start.saturating_add(limit.min(MAX_SCAN_PER_CALL)).min(n);
    (start..end)
        .filter_map(|i| get_attestation(i))
        .filter(|a| a.repo == repo && a.pr == pr)
        .collect()
}

#[ic_cdk::query]
pub fn count() -> u64 {
    COUNT.with(|c| *c.borrow().get())
}

#[ic_cdk::query]
pub fn log_root() -> String {
    hex::encode(current_root())
}

/// F-28: atomic `(count, root)` snapshot in a single query call. Clients
/// must not pair separate `count`/`log_root` queries: re-reading `count`
/// around `log_root` cannot detect a root-only rewrite at the same count
/// (reconcile after a trap, or a fork replacing the tip entry), nor an
/// append followed by a reconcile that truncates count back to the
/// first-read value under a different root. Both fields are read here
/// within one execution, so no update/reconcile can interleave between
/// them and the pair always describes one instant of the log.
/// F-14/F-32: report the effective LOG tip (the same bound scans and
/// verify use) paired with the ROOT cell, both read within this one
/// execution. `chain_snapshot().0 > count()` is the query-visible
/// signal that the effective tip is an orphan not yet reconciled into
/// COUNT; when the ROOT write also trapped, verify still fails closed
/// at that tip until the next update reconciles COUNT/ROOT. Clients
/// must not treat the snapshot count as the COUNT cell.
#[ic_cdk::query]
pub fn chain_snapshot() -> (u64, String) {
    // F-14: report the effective LOG tip (same bound verify/scan paths
    // use) paired with ROOT in one execution, so an unreconciled orphan
    // is visible to client verification instead of spuriously failing.
    // F-3: report the CLEAN tip count paired with ROOT — when a corrupt
    // raw suffix sits beyond a ROOT-matching last valid entry, the
    // raw effective count would pair ROOT with a count whose tip
    // window includes the hidden corrupt index and always fails,
    // while canister verify certifies the clean tip. Snapshot and
    // verify now agree on the same tip.
    (clean_tip_count(), log_root())
}

/// F-39: a broken predecessor link must trap instead of falling back to
/// the persisted ROOT, which would append an entry whose `prev_hash`
/// forks from its predecessor and can never verify via the chain walk.
fn require_prev_root(log_index: u64, prev_root: Option<[u8; 32]>) -> [u8; 32] {
    match prev_root {
        Some(r) => r,
        None => panic!(
            "attest: predecessor chain broken at index {log_index}; refusing to append an unverifiable entry"
        ),
    }
}

fn entry_input(a: &Attestation) -> AttestationInput {
    AttestationInput {
        repo: a.repo.clone(),
        pr: a.pr,
        commit_sha: a.commit_sha.clone(),
        reviewer_principal: a.reviewer_principal.clone(),
        score: a.score.clone(),
        verdict: a.verdict.clone(),
        findings_hash: a.findings_hash.clone(),
        ci_run_id: a.ci_run_id.clone(),
    }
}

/// One chain step: `entry.prev_hash` must name `prev_root` and the
/// recomputed hash must equal the stored `entry_hash`. Stored fields are
/// hashed verbatim, so legacy (pre-normalization) uppercase entries still
/// recompute to the hash that was stored for them.
fn recompute_entry(entry: &Attestation, prev_root: &[u8; 32]) -> Option<[u8; 32]> {
    // F-90: bind the submitting identity on every verified entry, not
    // only in the full-field check — a legacy/controller-forged entry
    // with attested_by != reviewer_principal is chain-consistent but
    // was never made by the named reviewer.
    if !binding_ok(entry) {
        return None;
    }
    // F-53: legacy uppercase stored hashes compare case-insensitively
    // (hex digests are case-insensitive); the hash itself is recomputed
    // over the stored `prev_hash` verbatim above via chain_hash input.
    if !entry.prev_hash.eq_ignore_ascii_case(&hex::encode(prev_root)) {
        return None;
    }
    let root = chain_hash(
        prev_root,
        &entry.prev_hash,
        entry.log_index,
        &entry_input(entry),
        entry.timestamp,
        &entry.attested_by,
    );
    hex::encode(root).eq_ignore_ascii_case(&entry.entry_hash).then_some(root)
}

/// True iff `entries` is a consecutive suffix that links step-by-step
/// from `prev_root` all the way to `root_hex` (the certified chain
/// root). This proves canonical-chain membership for any index, not
/// only the tip: a forked suffix whose tip differs from the root fails
/// even when its internal links are self-consistent.
fn suffix_reaches_root(entries: &[Attestation], mut prev_root: [u8; 32], root_hex: &str) -> bool {
    if entries.is_empty() {
        return false;
    }
    let mut expected_index = entries[0].log_index;
    for entry in entries {
        if entry.log_index != expected_index {
            return false;
        }
        match recompute_entry(entry, &prev_root) {
            Some(root) => prev_root = root,
            None => return false,
        }
        expected_index = match expected_index.checked_add(1) {
            Some(v) => v,
            None => return false,
        };
    }
    hex::encode(prev_root).eq_ignore_ascii_case(root_hex)
}

/// Verification as an update call: the answer is consensus-certified.
/// Checks the findings hash (case-insensitively: hex digests are
/// case-insensitive, storage is canonical lowercase), then walks every
/// successor to the tip recomputing each link, requiring the tip to
/// match the certified chain root — so non-tip entries prove they are
/// on the canonical chain, not merely internally consistent. Entries
/// more than one window behind the tip fail closed here (F-78); use
/// `verify_attestation[_full]_bounded` + `verify_attestation_range`
/// window chaining for those, never a stored-entry_hash window.
/// F-95: recompute an entry's own root from its `prev_hash` anchor;
/// returns Some only when the recomputed hash equals the stored
/// `entry_hash` (never trust the stored hash alone).
fn recomputed_entry_root(entry: &Attestation) -> Option<[u8; 32]> {
    let bytes = hex::decode(&entry.prev_hash).ok()?;
    if bytes.len() != 32 {
        return None;
    }
    let mut prev_root = [0u8; 32];
    prev_root.copy_from_slice(&bytes);
    recompute_entry(entry, &prev_root)
}

fn prev_root_for(log_index: u64, advance_checkpoint_first: bool) -> Option<[u8; 32]> {
    if log_index == 0 {
        // F-19/F-20: genesis is never a free-floating constant — tie it
        // to the stored genesis entry (self-valid against the zero root,
        // and matching its persisted certification when one exists) so
        // a forged prefix cannot start a window from an unchecked root.
        let e0 = get_attestation(0)?;
        if e0.log_index != 0 || !stored_entry_self_valid(0, &e0) {
            return None;
        }
        if let Some(cert) = certified_root(0) {
            if recomputed_entry_root(&e0) != Some(cert) {
                return None;
            }
        }
        return Some(genesis_root());
    }
    let prev = get_attestation(log_index - 1)?;
    if prev.log_index != log_index - 1 {
        return None;
    }
    // F-15/F-42/F-47: the predecessor must be checkpoint-anchored
    // valid when reachable. Only the attest (write) path may advance
    // the persisted checkpoint toward it; verify paths pass
    // `advance_checkpoint_first=false` so a verify call is read-only
    // w.r.t. CHECKPOINT (F-3) and can never turn a caller-supplied
    // window into the anchor for later calls.
    if advance_checkpoint_first {
        advance_checkpoint_toward(log_index - 1);
    }
    if !is_valid_stored_entry(log_index - 1, &prev) {
        if !stored_entry_self_valid(log_index - 1, &prev) {
            return None;
        }
        if advance_checkpoint_first {
            // F-5 (round-2): the attest (write) path has no caller
            // window-end tie after this call, so local linkage alone
            // must never make a forked pair canonical. Require an
            // O(1) consensus tie: checkpoint-covered (recomputes to
            // the anchor root, or links to a self-valid successor
            // toward it), recomputes exactly to ROOT (tip), or
            // extends ROOT by one (prev_hash == ROOT, orphan tip).
            let pred = log_index - 1;
            let (a_next, a_root) = trusted_checkpoint_anchor();
            // F-18: walk successors to the anchor root instead of a
            // one-step link check, so a tampered predecessor+successor
            // pair cannot pass as checkpoint-covered.
            let covered = if !(a_next > 0 && pred < a_next) {
                false
            } else if pred + 1 == a_next {
                recomputed_entry_root(&prev) == Some(a_root)
            } else if a_next - (pred + 1) > MAX_CHAIN_WALK_PER_CALL {
                false
            } else {
                match recomputed_entry_root(&prev) {
                    Some(mut r) => {
                        let mut ok = true;
                        for i in (pred + 1)..a_next {
                            let Some(s) = get_attestation(i) else {
                                ok = false;
                                break;
                            };
                            if s.log_index != i {
                                ok = false;
                                break;
                            }
                            match recompute_entry(&s, &r) {
                                Some(nr) => r = nr,
                                None => {
                                    ok = false;
                                    break;
                                }
                            }
                        }
                        ok && r == a_root
                    }
                    None => false,
                }
            };
            let tip_tied = root_cell_ok()
                && (recomputed_entry_root(&prev) == Some(current_root())
                    || prev.prev_hash.eq_ignore_ascii_case(&hex::encode(current_root())));
            if !covered && !tip_tied {
                return None;
            }
        } else {
            // F-55: the verify path must enforce the same trusted-anchor
            // tie as the write path — a predecessor whose `prev_hash`
            // merely links to the entry before it (2-entry local linkage)
            // can be a self-consistent fork pair, so returning its stored
            // root would let recompute walks start from an unanchored root.
            // Accept only a consensus tie: covered by the ROOT-tied
            // checkpoint anchor, recomputing to ROOT (or extending it),
            // matching its per-entry certification, walking forward to
            // the anchor/ROOT tip, reachable from the anchor root, or —
            // on a log too long for one genesis-to-ROOT walk — reachable
            // from genesis within budget (downstream window ties to the
            // tip/anchor still gate public verify calls). Read-only: no
            // checkpoint advance on this path (F-3).
            let pred = log_index - 1;
            let recomputed_pred = recomputed_entry_root(&prev);
            let (a_next, a_root) = trusted_checkpoint_anchor();
            let covered = if !(a_next > 0 && pred < a_next) {
                false
            } else if pred + 1 == a_next {
                recomputed_pred == Some(a_root)
            } else if a_next - (pred + 1) > MAX_CHAIN_WALK_PER_CALL {
                false
            } else {
                match recomputed_pred {
                    Some(mut r) => {
                        let mut ok = true;
                        for i in (pred + 1)..a_next {
                            let Some(s) = get_attestation(i) else {
                                ok = false;
                                break;
                            };
                            if s.log_index != i {
                                ok = false;
                                break;
                            }
                            match recompute_entry(&s, &r) {
                                Some(nr) => r = nr,
                                None => {
                                    ok = false;
                                    break;
                                }
                            }
                        }
                        ok && r == a_root
                    }
                    None => false,
                }
            };
            let tip_tied = root_cell_ok()
                && (recomputed_pred == Some(current_root())
                    || prev
                        .prev_hash
                        .eq_ignore_ascii_case(&hex::encode(current_root())));
            let certified_tied =
                recomputed_pred.is_some() && certified_root(pred) == recomputed_pred;
            let forward_tied = recomputed_pred.is_some_and(|r| {
                forward_walk_ties(pred + 1, a_next, a_root, r)
                    || (tip_end_is_clean(effective_count())
                        && forward_walk_ties(pred + 1, effective_count(), current_root(), r))
            });
            let anchor_tied = a_next > 0
                && pred >= a_next
                && recomputed_pred
                    .is_some_and(|r| forward_walk_ties(a_next, pred + 1, r, a_root));
            // F-80: no genesis_tied clause. Walking genesis..=pred and
            // comparing to a recomputed_pred derived from pred's own
            // attacker-controlled prev_hash is tautological for any
            // self-consistent fork prefix; it supplied a start root
            // whose downstream tie could itself recurse into this
            // clause. removed; covered/tip/certified/forward/anchor
            // ties above are the only acceptances.
            let genesis_tied = false;
            if !(covered || tip_tied || certified_tied || forward_tied || anchor_tied || genesis_tied)
            {
                return None;
            }
        }
    }
    // F-7: anchor to the predecessor's stored entry_hash, requiring the
    // root recomputed from its prev_hash+fields to equal that stored
    // hash byte-for-byte, instead of trusting the recomputed value.
    let stored = stored_entry_root(&prev)?;
    let recomputed = recomputed_entry_root(&prev)?;
    (recomputed == stored).then_some(stored)
}

/// F-8/F-95/F-101: a caller-supplied expected root is always respected,
/// including at the tip (so a caller pinning a root to detect a
/// fork/reorg is never silently certified against a different root).
/// Only an empty expectation at the tip anchors inside consensus (the
/// certified ROOT). F-17: an empty expectation for an intermediate
/// window must never anchor to the stored end-of-window entry_hash —
/// that proved only internal consistency, not canonical membership —
/// so it yields "" (no hex root can match it) and verification fails
/// closed. Callers chaining intermediate windows must supply the
/// window end root explicitly and chain the final window to the tip.
fn effective_end_root(end: u64, expected_end_root: &str) -> String {
    if !expected_end_root.is_empty() {
        return expected_end_root.to_string();
    }
    // F-32: tip means the effective (LOG-tip) tip, matching the bound
    // used by scans/verify so an unreconciled orphan is not excluded.
    if tip_end_is_clean(end) {
        hex::encode(current_root())
    } else {
        String::new()
    }
}

/// F-31: a bounded window proves canonical-chain membership only when
/// its recomputed end root is tied to consensus state — the window ends
/// at the effective tip and lands on the ROOT cell, lands exactly on
/// the checkpoint anchor root, or ends before the anchor with its last
/// entry checkpoint-valid (linking forward to the anchor root). A
/// caller-supplied end root over a self-consistent fork fails all three
/// when the checkpoint sits at genesis (`anchor_next == 0`): genesis is
/// the window start anchor only, never proof of membership.
fn bounded_window_tied(
    end: u64,
    is_tip: bool,
    anchor_next: u64,
    end_root: [u8; 32],
    anchor_root: [u8; 32],
    root_cell: [u8; 32],
    end_links_to_anchor: bool,
) -> bool {
    if is_tip {
        return end_root == root_cell;
    }
    if anchor_next == 0 {
        return false;
    }
    if end == anchor_next {
        return end_root == anchor_root;
    }
    end < anchor_next && end_links_to_anchor
}

/// F-33: stream successors one at a time (no Vec of the whole suffix);
/// the tip itself is the O(1) case. For early entries in a long log,
/// clients walk bounded windows with `verify_attestation_range` so no
/// single call exceeds instruction limits.
/// F-68: recompute one bounded window `[log_index, end)` and require it
/// to end exactly at caller-supplied `expected_end_root`.
fn chain_window(log_index: u64, end: u64, expected_end_root: &str) -> bool {
    // Standalone window proof: must tie to tip ROOT / checkpoint anchor.
    chain_window_inner(log_index, end, expected_end_root, true)
}

// F-13: no composed (self-consistency-only) mode is exposed. Every
// public window below calls `chain_window` with `require_tie=true`:
// a `true` always means the recomputed end root ties to consensus
// tip ROOT or the ROOT-tied checkpoint anchor (including via
// per-entry certification under a covering trusted anchor), never
// merely to a caller-supplied root over a forked window. Composition
// across windows happens caller-side only as a conjunction of such
// tied windows under a stable snapshot (outbox `verify_chain`).

fn chain_window_inner(log_index: u64, end: u64, expected_end_root: &str, require_tie: bool) -> bool {
    // F-32: bound by the effective tip, not the lagging COUNT cell.
    if end <= log_index || end - log_index > MAX_SCAN_PER_CALL || end > effective_count() {
        return false;
    }
    // F-3: verify is read-only w.r.t. CHECKPOINT. The persisted
    // anchor (advanced only by attest/reconcile writes tied to ROOT)
    // is the sole anchor a window may tie to; walking the checkpoint
    // over this caller-supplied window and then accepting
    // `end == anchor_next` would let one verify call permanently
    // promote its own window to canonical. Windows ahead of a lagging
    // anchor fail closed until a write advances the anchor past them.
    // F-17: only a ROOT-tied anchor may tie a window.
    let (anchor_next, anchor_root) = trusted_checkpoint_anchor();
    let mut prev_root = match prev_root_for(log_index, false) {
        Some(r) => r,
        None => return false,
    };
    let start_root = prev_root;
    let mut passes_anchor_root = false;
    for i in log_index..end {
        let entry = match get_attestation(i) {
            Some(a) if a.log_index == i => a,
            _ => return false,
        };
        prev_root = match recompute_entry(&entry, &prev_root) {
            Some(r) => r,
            None => return false,
        };
        if i + 1 == anchor_next && prev_root == anchor_root {
            passes_anchor_root = true;
        }
    }
    // F-15: an empty expected root needs no caller-supplied end root
    // at all (previously fetched via an uncertified query): the tie
    // checks below anchor the recomputed end root to consensus
    // tip/anchor state themselves, and an untied empty-root window
    // fails there. A non-empty expectation is still enforced exactly.
    // F-47: an empty expected root is accepted ONLY at the clean tip
    // (where it anchors to the certified ROOT cell via the tie checks
    // below). An intermediate window must pin its exact end root —
    // skipping the exact-root check let a forward-walk/anchor tie
    // certify a window whose end root the caller never pinned to the
    // previous window's returned root, weakening composition.
    if expected_end_root.is_empty() {
        if !tip_end_is_clean(end) {
            return false;
        }
    } else if !hex::encode(prev_root).eq_ignore_ascii_case(expected_end_root) {
        return false;
    }
    if !require_tie && end != effective_count() {
        // Internal-only path (no public caller): exact-root
        // self-consistency. Public methods never reach here (F-13).
        return !expected_end_root.is_empty();
    }
    // F-13/F-16: a window fully covered by the trusted (ROOT-tied)
    // anchor ties when both its start predecessor and its last
    // entry match their per-entry certifications.
    // F-19/F-20: for a genesis-start window the vacuous
    // `start_root == genesis_root()` proved nothing — require the
    // stored genesis entry itself to match its certification.
    let genesis_tied = log_index == 0
        && start_root == genesis_root()
        && certified_root(0).is_some_and(|cert| {
            get_attestation(0).is_some_and(|e0| {
                e0.log_index == 0 && recomputed_entry_root(&e0) == Some(cert)
            })
        });
    let certified_tied = anchor_next > 0
        && anchor_next >= end
        && certified_root(end - 1) == Some(prev_root)
        && (genesis_tied
            || (log_index > 0 && certified_root(log_index - 1) == Some(start_root)));
    // F-31/F-41: caller-supplied end root alone proves only window
    // self-consistency; require a canonical tie: tip ROOT cell,
    // checkpoint anchor (end or a crossed anchor root inside the
    // window), or a last entry linking forward to the anchor.
    let end_links_to_anchor = end > 0
        && get_attestation(end - 1).is_some_and(|e| {
            e.log_index == end - 1 && is_valid_stored_entry(end - 1, &e)
        });
    bounded_window_tied(
        end,
        tip_end_is_clean(end),
        anchor_next,
        prev_root,
        anchor_root,
        current_root(),
        end_links_to_anchor,
    ) || (anchor_next > 0 && log_index < anchor_next && anchor_next < end && passes_anchor_root)
        // F-30/F-28: successor/anchor walks are each <=MAX_SCAN_PER_CALL
        // (100) recomputations and target only a ROOT-tied anchor
        // (`trusted_checkpoint_anchor`, F-29) or a clean tip — a
        // self-consistent fork cannot land on either root.
        || forward_walk_ties(end, anchor_next, anchor_root, prev_root)
        || (tip_end_is_clean(effective_count())
            && forward_walk_ties(end, effective_count(), current_root(), prev_root))
        || anchor_walk_ties(anchor_next, anchor_root, log_index, start_root)
        || certified_tied
        // F-39 (round-4): no unconditional explicit-root fallback. A
        // non-empty caller-supplied root (e.g. from an uncertified
        // outbox query) only proves window self-consistency, so it
        // must ALSO tie above to tip ROOT / checkpoint anchor; a
        // stale or fork prefix root fails closed here.
}

/// F-68/F-78/F-81: only near-tip entries are certified here, by
/// walking successors to the certified tip root via
/// `suffix_reaches_root` (production use, not tests only). Entries
/// beyond one window from the tip fail closed: checking a bounded
/// window against a stored `entry_hash` from the same log would prove
/// only internal consistency of that window, not membership in the
/// canonical chain ending at the certified `log_root`, so a forked
/// window would falsely return true. Historical entries use
/// `verify_attestation[_full]_bounded` + chained
/// `verify_attestation_range` windows to the tip (outbox).
fn chain_certified(log_index: u64) -> bool {
    // F-32: bound by the effective tip so scan-visible orphans are judged
    // by the same tip (suffix must still reach the ROOT cell).
    let n = clean_tip_count();
    if log_index >= n {
        return false;
    }
    // F-30/F-40: certify only at the clean tip — a corrupt raw suffix
    // beyond a ROOT-matching last valid entry is logically dropped
    // by `clean_tip_count`; any other corrupt tip fails closed here
    // until a write-path reconcile prunes it (below).
    if !tip_end_is_clean(n) {
        return false;
    }
    // F-16: deep certified entry under a covering trusted anchor.
    if let Some(e) = get_attestation(log_index) {
        let (a_next, a_root) = trusted_checkpoint_anchor();
        // F-77/F-82: cert==recomputed alone never trusts a deep entry.
        // Require a ROOT-tied anchor actually covering idx (a_next>0
        // from trusted_checkpoint_anchor, which falls back to genesis
        // when untied/>1 window behind tip — then this path is off and
        // idx>100 behind tip/clean tip fails closed below), PLUS
        // successor linkage: the next entry must recompute from rec
        // to its own certification (or rec==a_root at the anchor), and
        // predecessor linkage (prev recomputes to e.prev_hash, genesis
        // for idx 0). A recertified tampered pair breaks the link to
        // the next canonical entry; a prune-kept entry whose linkage
        // broke (F-82) fails the predecessor check.
        if a_next > log_index {
            let pred_ok = if log_index == 0 {
                e.prev_hash.eq_ignore_ascii_case(&hex::encode(genesis_root()))
            } else {
                get_attestation(log_index - 1).is_some_and(|p| {
                    p.log_index == log_index - 1
                        && p.entry_hash.eq_ignore_ascii_case(&e.prev_hash)
                        && recomputed_entry_root(&p).is_some_and(|r| hex::encode(r).eq_ignore_ascii_case(&e.prev_hash))
                })
            };
            if pred_ok {
                if let (Some(cert), Some(rec)) =
                    (certified_root(log_index), recomputed_entry_root(&e))
                {
                    if cert == rec {
                        return if log_index + 1 == a_next {
                            rec == a_root
                        } else {
                            get_attestation(log_index + 1).is_some_and(|s| {
                                s.log_index == log_index + 1
                                    && s.prev_hash.eq_ignore_ascii_case(&e.entry_hash)
                                    && recompute_entry(&s, &rec).is_some_and(|sr| {
                                        certified_root(log_index + 1) == Some(sr) || sr == a_root
                                    })
                            })
                        };
                    }
                }
            }
        }
    }
    if within_verify_window(log_index, n) {
        let mut entries = Vec::with_capacity((n - log_index) as usize);
        for i in log_index..n {
            match get_attestation(i) {
                Some(a) if a.log_index == i => entries.push(a),
                _ => return false,
            }
        }
        return match prev_root_for(log_index, false) {
            Some(prev) => suffix_reaches_root(&entries, prev, &log_root()),
            None => false,
        };
    }
    // F-23: deep entries verify against the trusted checkpoint anchor
    // (ROOT-tied) by walking successors to the anchor root within the
    // walk budget, instead of silently failing beyond one window from
    // the tip; beyond the budget they still fail closed.
    let (anchor_next, anchor_root) = trusted_checkpoint_anchor();
    if anchor_next > log_index && anchor_next - log_index <= MAX_CHAIN_WALK_PER_CALL {
        let Some(mut root) = prev_root_for(log_index, false) else {
            return false;
        };
        for i in log_index..anchor_next {
            let Some(e) = get_attestation(i) else {
                return false;
            };
            if e.log_index != i {
                return false;
            }
            match recompute_entry(&e, &root) {
                Some(r) => root = r,
                None => return false,
            }
        }
        return root == anchor_root;
    }
    if n - log_index <= MAX_CHAIN_WALK_PER_CALL {
        let Some(mut root) = prev_root_for(log_index, false) else {
            return false;
        };
        for i in log_index..n {
            let Some(e) = get_attestation(i) else {
                return false;
            };
            if e.log_index != i {
                return false;
            }
            match recompute_entry(&e, &root) {
                Some(r) => root = r,
                None => return false,
            }
        }
        return root == current_root();
    }
    false
}

#[ic_cdk::update]
pub fn verify_attestation(log_index: u64, expected_findings_hash: String) -> bool {
    let target = match get_attestation(log_index) {
        Some(a) => a,
        None => return false,
    };
    if target.log_index != log_index
        || !target
            .findings_hash
            .eq_ignore_ascii_case(&expected_findings_hash)
        // F-90/F-51: default verify binds attested_by == reviewer_principal
        // in exact canonical stored spelling.
        || !binding_ok(&target)
    {
        return false;
    }
    chain_certified(log_index)
}

/// F-68: findings-hash check inside consensus plus a bounded window to a
/// caller-supplied end root — succeeds for historical entries that are
/// more than one window behind the tip.
#[ic_cdk::update]
pub fn verify_attestation_bounded(
    log_index: u64,
    expected_findings_hash: String,
    end_index: u64,
    expected_end_root: String,
) -> bool {
    let target = match get_attestation(log_index) {
        Some(a) => a,
        None => return false,
    };
    if target.log_index != log_index
        || !target
            .findings_hash
            .eq_ignore_ascii_case(&expected_findings_hash)
        || !binding_ok(&target)
    {
        return false;
    }
    // F-13: public window must tie to tip/anchor (incl. certification).
    chain_window(log_index, end_index, &expected_end_root)
}

/// F-34+F-35: certified check of *all* caller-supplied expected fields
/// (not just findings_hash), including `attested_by == reviewer_principal`
/// so a legacy/forged controller entry cannot verify. Clients must pass
/// locally-known expected fields, never fields copied from an
/// uncertified query readback.
/// All expected-field comparisons incl. `attested_by == reviewer_principal`
/// (F-34+F-35); `expected` must already be normalized.
fn expected_matches(target: &Attestation, log_index: u64, expected: &AttestationInput) -> bool {
    target.log_index == log_index
        && target.repo == expected.repo
        && target.pr == expected.pr
        && target.commit_sha.eq_ignore_ascii_case(&expected.commit_sha)
        // F-61: exact stored-spelling match (expected is normalized
        // to canonical by callers), agreeing with binding_ok below —
        // a legacy variant spelling fails here too, not only in
        // binding/recompute, so full verification is not
        // spelling-dependent beyond the documented fail-closed rule.
        && target.reviewer_principal == canonical_principal(&expected.reviewer_principal)
        && target.reviewer_principal == canonical_principal(&target.reviewer_principal)
        && target.score == expected.score
        && target.verdict == expected.verdict
        && target.findings_hash.eq_ignore_ascii_case(&expected.findings_hash)
        && target.ci_run_id == expected.ci_run_id
        && binding_ok(target)
}

#[ic_cdk::update]
pub fn verify_attestation_full(log_index: u64, expected: AttestationInput) -> bool {
    let mut expected = expected;
    if validate_input(&expected).is_err() {
        return false;
    }
    normalize_input(&mut expected);
    let target = match get_attestation(log_index) {
        Some(a) => a,
        None => return false,
    };
    expected_matches(&target, log_index, &expected) && chain_certified(log_index)
}

/// F-68: full-field check inside consensus plus a bounded window to a
/// caller-supplied end root, for entries far behind the tip.
#[ic_cdk::update]
pub fn verify_attestation_full_bounded(
    log_index: u64,
    expected: AttestationInput,
    end_index: u64,
    expected_end_root: String,
) -> bool {
    let mut expected = expected;
    if validate_input(&expected).is_err() {
        return false;
    }
    normalize_input(&mut expected);
    let target = match get_attestation(log_index) {
        Some(a) => a,
        None => return false,
    };
    expected_matches(&target, log_index, &expected)
        // F-13: tied window only (see verify_attestation_bounded).
        && chain_window(log_index, end_index, &expected_end_root)
}

/// Bounded window: `[start,end)` must link consecutively and end at
/// `expected_end_root`. Chain windows per call (<=MAX_SCAN_PER_CALL, F-51).
#[ic_cdk::update]
pub fn verify_attestation_range(start: u64, end: u64, expected_end_root: String) -> bool {
    // F-13: every window returned true here is tied to consensus
    // tip ROOT / trusted checkpoint anchor; self-consistent fork
    // windows never certify. Outbox verify_chain additionally
    // requires every contiguous window to the tip plus a stable
    // snapshot.
    chain_window(start, end, &expected_end_root)
}

ic_cdk::export_candid!();

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> AttestationInput {
        AttestationInput {
            repo: "swcstudiospace/Cosmo".to_string(),
            pr: 246,
            commit_sha: "ba29f223ba29f223ba29f223ba29f223ba29f223".to_string(),
            reviewer_principal: "7nnh4-i2ofs-jmnjh-mutdi-ualnq-ig6ki-7h7w3-cpnt7-dweze-ubzph-7q"
                .to_string(),
            score: "2/5".to_string(),
            verdict: "changes-requested".to_string(),
            findings_hash: "a".repeat(64),
            ci_run_id: "123456789".to_string(),
        }
    }

    fn genesis_prev_hash() -> String {
        hex::encode(genesis_root())
    }

    #[test]
    fn chain_is_deterministic() {
        let a = chain_hash(&genesis_root(), &genesis_prev_hash(), 0, &sample(), 1_700_000_000, "caller-x");
        let b = chain_hash(&genesis_root(), &genesis_prev_hash(), 0, &sample(), 1_700_000_000, "caller-x");
        assert_eq!(a, b);
    }

    #[test]
    fn chain_detects_field_tamper() {
        let mut tampered = sample();
        let a = chain_hash(&genesis_root(), &genesis_prev_hash(), 0, &sample(), 1_700_000_000, "caller-x");
        tampered.score = "5/5".to_string();
        let b = chain_hash(&genesis_root(), &genesis_prev_hash(), 0, &tampered, 1_700_000_000, "caller-x");
        assert_ne!(a, b, "changing the score must change the entry hash");
    }

    #[test]
    fn chain_detects_prev_hash_tamper() {
        let a = chain_hash(&genesis_root(), &genesis_prev_hash(), 0, &sample(), 1_700_000_000, "caller-x");
        let b = chain_hash(&genesis_root(), &"f".repeat(64), 0, &sample(), 1_700_000_000, "caller-x");
        assert_ne!(a, b, "changing prev_hash must change the entry hash");
    }

    #[test]
    fn chain_detects_order_tamper() {
        let a = chain_hash(&genesis_root(), &genesis_prev_hash(), 0, &sample(), 1_700_000_000, "caller-x");
        let b = chain_hash(&a, &hex::encode(a), 1, &sample(), 1_700_000_100, "caller-x");
        let c = chain_hash(&genesis_root(), &genesis_prev_hash(), 1, &sample(), 1_700_000_100, "caller-x");
        assert_ne!(b, c, "the same entry at a different chain position must differ");
    }

    #[test]
    fn only_the_reviewer_principal_is_authorized() {
        let reviewer = "7nnh4-i2ofs-jmnjh-mutdi-ualnq-ig6ki-7h7w3-cpnt7-dweze-ubzph-7q";
        assert!(is_authorized_caller(reviewer, reviewer));
        assert!(!is_authorized_caller(
            "aaaaa-aa",
            reviewer
        ));
        assert!(!is_authorized_caller("aaaaa-aa", "aaaaa-aa"), "F-27: management principal can never attest");
        assert!(!is_authorized_caller("2vxsx-fae", "2vxsx-fae"));
        assert!(!is_authorized_caller("forge-p", "forge-p"));
        assert!(!is_authorized_caller("", ""));
    }

    #[test]
    fn validate_accepts_sample_and_rejects_each_bad_field() {
        assert!(validate_input(&sample()).is_ok());
        let cases: Vec<Box<dyn Fn(&mut AttestationInput)>> = vec![
            Box::new(|i| i.repo = String::new()),
            Box::new(|i| i.repo = "x".repeat(129)),
            Box::new(|i| i.reviewer_principal = String::new()),
            Box::new(|i| i.reviewer_principal = "aaaaa-aa".to_string()), // F-27 management principal
            Box::new(|i| i.reviewer_principal = "2vxsx-fae".to_string()), // anonymous
            Box::new(|i| i.score = String::new()),
            Box::new(|i| i.score = "x".repeat(17)),
            Box::new(|i| i.verdict = String::new()),
            Box::new(|i| i.ci_run_id = "x".repeat(129)),
            Box::new(|i| i.commit_sha = "ba29f223".to_string()),
            Box::new(|i| i.commit_sha = "g".repeat(40)),
            Box::new(|i| i.findings_hash = "a".repeat(63)),
            Box::new(|i| i.findings_hash = "z".repeat(64)),
            Box::new(|i| i.score = "9/9".to_string()),
            Box::new(|i| i.score = "6/5".to_string()),
            Box::new(|i| i.verdict = "approved".to_string()),
        ];
        for mutate in cases {
            let mut bad = sample();
            mutate(&mut bad);
            assert!(validate_input(&bad).is_err(), "must reject {bad:?}");
        }
    }

    #[test]
    fn normalize_and_dedup_are_case_insensitive_for_hex() {
        let mut upper = sample();
        upper.commit_sha = upper.commit_sha.to_uppercase();
        upper.findings_hash = "A".repeat(64);
        assert!(validate_input(&upper).is_ok());
        assert_eq!(dedup_key(&upper, "caller-x"), dedup_key(&sample(), "caller-x"));
        assert_ne!(dedup_key(&sample(), "caller-x"), dedup_key(&sample(), "other"), "attested_by must be in dedup key (F-39)");
        normalize_input(&mut upper);
        assert_eq!(upper, sample());
    }

    #[test]
    fn principal_spelling_variants_canonicalize_and_dedup() {
        // F-57: uppercase and undashed spellings are the same principal.
        let canonical = sample().reviewer_principal.clone();
        for variant in [
            canonical.to_uppercase(),
            canonical.replace('-', ""),
            canonical.replace('-', "").to_uppercase(),
        ] {
            let mut v = sample();
            v.reviewer_principal = variant;
            assert_eq!(canonical_principal(&v.reviewer_principal), canonical);
            assert_eq!(dedup_key(&v, "caller-x"), dedup_key(&sample(), "caller-x"));
            normalize_input(&mut v);
            assert_eq!(v.reviewer_principal, canonical);
        }
    }

    #[test]
    fn quota_and_verify_window_bounds() {
        assert!(!quota_exceeded(MAX_ATTESTATIONS_PER_REVIEWER - 1));
        assert!(quota_exceeded(MAX_ATTESTATIONS_PER_REVIEWER));
        assert!(within_verify_window(5, 5 + MAX_SCAN_PER_CALL));
        assert!(!within_verify_window(5, 5 + MAX_SCAN_PER_CALL + 1));
        assert!(!within_verify_window(6, 5));
    }

    #[test]
    fn global_cap_and_allowlist_gate_bounds() {
        assert!(!global_cap_exceeded(MAX_TOTAL_ATTESTATIONS - 1));
        assert!(global_cap_exceeded(MAX_TOTAL_ATTESTATIONS));
        // F-77: fail-closed — empty allowlist admits nobody, incl. after
        // delisting the last reviewer; only listed principals attest.
        assert!(!attest_gate_allows(true, false));
        // F-33: empty allowlist admits nobody, even if reported listed.
        assert!(!attest_gate_allows(true, true));
        assert!(orphan_adoption_allowed(MAX_ATTESTATIONS_PER_REVIEWER - 1));
        assert!(!orphan_adoption_allowed(MAX_ATTESTATIONS_PER_REVIEWER));
        assert!(attest_gate_allows(false, true));
        assert!(!attest_gate_allows(false, false));
        // F-78: far entries are outside the certified window (fail closed,
        // never degrade to a stored-entry_hash window check).
        assert!(!within_verify_window(0, MAX_SCAN_PER_CALL + 1));
        assert!(within_verify_window(0, MAX_SCAN_PER_CALL));
    }

    fn record_at(idx: u64, ts: u64, prev_root: [u8; 32]) -> Attestation {
        let input = sample();
        let attested_by = input.reviewer_principal.clone();
        let prev_hash = hex::encode(prev_root);
        let h = chain_hash(&prev_root, &prev_hash, idx, &input, ts, &attested_by);
        Attestation::from_input(&input, idx, ts, attested_by, prev_hash, hex::encode(h))
    }

    fn root_of(a: &Attestation) -> [u8; 32] {
        hex::decode(&a.entry_hash).unwrap().try_into().unwrap()
    }

    #[test]
    fn suffix_must_reach_certified_root_not_just_tip() {
        let e0 = record_at(0, 100, genesis_root());
        let e1 = record_at(1, 200, root_of(&e0));
        let e2 = record_at(2, 300, root_of(&e1));
        let root = e2.entry_hash.clone();
        assert!(suffix_reaches_root(&[e0.clone(), e1.clone(), e2.clone()], genesis_root(), &root));
        // Non-tip membership: suffix from e1 reaches the root via e2.
        assert!(suffix_reaches_root(&[e1.clone(), e2.clone()], root_of(&e0), &root));
        // Forked suffix: internally consistent links, different tip.
        let f1 = record_at(1, 999, root_of(&e0));
        let f2 = record_at(2, 1000, root_of(&f1));
        assert_ne!(f2.entry_hash, root);
        assert!(!suffix_reaches_root(&[f1.clone(), f2.clone()], root_of(&e0), &root));
        assert!(suffix_reaches_root(&[f1, f2.clone()], root_of(&e0), &f2.entry_hash));
        // Broken link / truncated suffix also fail against the root.
        assert!(!suffix_reaches_root(&[e1], root_of(&e0), &root));
        assert!(!suffix_reaches_root(&[], genesis_root(), &root));
    }

    #[test]
    fn attested_by_mismatch_fails_recompute() {
        // F-90: self-consistent hash but forged submitter must not verify.
        let input = sample();
        let prev_hash = hex::encode(genesis_root());
        let h = chain_hash(&genesis_root(), &prev_hash, 0, &input, 100, "aaaaa-aa");
        let forged = Attestation::from_input(&input, 0, 100, "aaaaa-aa".to_string(), prev_hash, hex::encode(h));
        assert!(recompute_entry(&forged, &genesis_root()).is_none());
        assert!(!suffix_reaches_root(&[forged.clone()], genesis_root(), &forged.entry_hash));
    }

    #[test]
    fn noncanonical_principal_spelling_fails_binding() {
        // F-51: variant spellings (uppercase/undashed) of the same
        // principal canonicalize equal but are not the stored form —
        // binding/recompute must reject them.
        let reviewer = sample().reviewer_principal.clone();
        let variant = reviewer.to_uppercase();
        let input = sample();
        let prev_hash = hex::encode(genesis_root());
        let h = chain_hash(&genesis_root(), &prev_hash, 0, &input, 100, &variant);
        let mut legacy = Attestation::from_input(&input, 0, 100, variant.clone(), prev_hash, hex::encode(h));
        legacy.reviewer_principal = variant;
        assert!(!binding_ok(&legacy), "non-canonical spelling must not bind");
        assert!(recompute_entry(&legacy, &genesis_root()).is_none());
        // F-61: expected_matches must agree with binding_ok — variant
        // spelling fails the full-field check itself, canonical passes.
        let mut exp = sample();
        normalize_input(&mut exp);
        assert!(!expected_matches(&legacy, 0, &exp), "F-61: variant spelling must fail expected_matches");
        assert!(expected_matches(&record_at(0, 100, genesis_root()), 0, &exp));
        let canonical_entry = record_at(0, 100, genesis_root());
        assert!(binding_ok(&canonical_entry));
        // F-45: structured result path — delisted reviewer is an
        // in-band NotAllowlisted error, not a trap.
        reset_test_state();
        assert_eq!(
            attest_with_caller_result(sample(), &reviewer, 100),
            Err(AttestError::NotAllowlisted)
        );
    }

    #[test]
    fn corrupt_tip_reconciles_to_last_valid_not_genesis() {
        reset_test_state();
        // F-2: a corrupt tip (u64::MAX sentinel) is not a valid entry;
        // COUNT/ROOT derive from the last valid entry, genesis only
        // when no valid entry exists at all.
        let e0 = record_at(0, 100, genesis_root());
        let e1 = record_at(1, 200, root_of(&e0));
        let mut sentinel = e1.clone();
        sentinel.log_index = u64::MAX;
        assert!(!is_valid_stored_entry(2, &sentinel));
        // F-18: predecessor idx-1 is not stored here, so e1 fails closed.
        assert!(!is_valid_stored_entry(1, &e1));
        let (count, root) = reconcile_target(Some(&(1, e1.clone())), genesis_root());
        assert_eq!(count, 2);
        assert_eq!(root, root_of(&e1));
        let (count0, root0) = reconcile_target(None, root_of(&e1));
        assert_eq!((count0, root0), (0, genesis_root()));
    }

    #[test]
    fn forged_stored_entry_is_invalid_and_not_adopted() {
        // F-9: matching log_index with bogus hash/fields/binding must
        // not be adopted as the valid tip.
        // F-73: libtest reuses worker threads; reset/plant canonical
        // state so leftover LOG/ROOT/CHECKPOINT cannot untie genesis.
        reset_test_state();
        let e0 = record_at(0, 100, genesis_root());
        plant(&[(0, e0.clone())], root_of(&e0), 1);
        assert!(is_valid_stored_entry(0, &e0));
        let mut bogus = e0.clone();
        bogus.entry_hash = "f".repeat(64);
        assert!(!is_valid_stored_entry(0, &bogus));
        let (_, root) = reconcile_target(Some(&(0, bogus)), genesis_root());
        assert_eq!(root, genesis_root(), "bogus stored hash must not become ROOT");
        let mut tampered = e0.clone();
        tampered.score = "5/5".to_string();
        assert!(!is_valid_stored_entry(0, &tampered));
        let mut mismatch = e0.clone();
        mismatch.attested_by = "aaaaa-aa".to_string();
        assert!(!is_valid_stored_entry(0, &mismatch));
        // F-40: a successor linking to a forged predecessor is invalid
        // even though the immediate predecessor link matches.
        let e1 = record_at(1, 200, root_of(&e0));
        let stored = std::collections::HashMap::from([(0u64, e0.clone())]);
        assert!(chain_valid_to_genesis(1, &e1, |i| stored.get(&i).cloned()));
        let mut forged0 = e0.clone();
        forged0.entry_hash = "f".repeat(64);
        let f1 = record_at(1, 200, {
            let mut r = [0u8; 32];
            r.copy_from_slice(&hex::decode(&forged0.entry_hash).unwrap());
            r
        });
        let stored = std::collections::HashMap::from([(0u64, forged0)]);
        assert!(!chain_valid_to_genesis(1, &f1, |i| stored.get(&i).cloned()));
        // F-39: Some passes through; the attest path traps on None.
        assert_eq!(require_prev_root(1, Some(genesis_root())), genesis_root());
    }

    #[test]
    fn effective_end_root_respects_caller_at_tip() {
        reset_test_state();
        // F-8: a non-empty caller expectation is never replaced by ROOT.
        let pinned = "f".repeat(64);
        assert_eq!(effective_end_root(count(), &pinned), pinned);
        assert_eq!(effective_end_root(count(), ""), hex::encode(current_root()));
        // F-17: empty root for an intermediate window never anchors to a
        // stored entry_hash; it fails closed instead of downgrading to
        // internal consistency.
        assert_eq!(effective_end_root(count().saturating_add(1), ""), "");
        assert_eq!(effective_end_root(5, &pinned), pinned);
    }

    #[test]
    fn buried_orphan_is_found_below_tip() {
        // F-16: orphan at idx0, later verdicts at idx1/idx2 on top.
        fn record_ci(idx: u64, ts: u64, prev_root: [u8; 32], ci: &str) -> Attestation {
            let mut input = sample();
            input.ci_run_id = ci.to_string();
            let attested_by = input.reviewer_principal.clone();
            let prev_hash = hex::encode(prev_root);
            let h = chain_hash(&prev_root, &prev_hash, idx, &input, ts, &attested_by);
            Attestation::from_input(&input, idx, ts, attested_by, prev_hash, hex::encode(h))
        }
        let e0 = record_ci(0, 100, genesis_root(), "orphan");
        let e1 = record_ci(1, 200, root_of(&e0), "later-1");
        let e2 = record_ci(2, 300, root_of(&e1), "later-2");
        let mut orphan_input = sample();
        orphan_input.ci_run_id = "orphan".to_string();
        let key = dedup_key(&orphan_input, &orphan_input.reviewer_principal);
        let entries = [(0u64, &e0), (1, &e1), (2, &e2)];
        // Newest-first scan finds the buried orphan, not just the tip.
        assert_eq!(
            find_orphan_index(entries.iter().rev().map(|(k, v)| (*k, (*v).clone())), &key, |_, _| true),
            Some(0)
        );
        // An invalid orphan is skipped (fail closed), never adopted.
        assert_eq!(
            find_orphan_index(entries.iter().rev().map(|(k, v)| (*k, (*v).clone())), &key, |k, _| k != 0),
            None
        );
        // F-1: scan is bounded to the newest MAX_SCAN_PER_CALL entries;
        // an orphan deeper than the window is not found (no O(n) scan).
        let mut deep: Vec<(u64, Attestation)> = Vec::new();
        let mut prev = genesis_root();
        for i in 0..=(MAX_SCAN_PER_CALL) {
            let e = record_ci(i, 100 + i, prev, &format!("deep-{i}"));
            prev = root_of(&e);
            deep.push((i, e));
        }
        let mut deep_input = sample();
        deep_input.ci_run_id = "deep-0".to_string();
        let deep_key = dedup_key(&deep_input, &deep_input.reviewer_principal);
        assert_eq!(
            find_orphan_index(deep.iter().rev().map(|(k, v)| (*k, (*v).clone())), &deep_key, |_, _| true),
            None,
            "orphan at depth MAX_SCAN_PER_CALL+1 must be outside the bounded window"
        );
        let mut near_input = sample();
        near_input.ci_run_id = "deep-1".to_string();
        let near_key = dedup_key(&near_input, &near_input.reviewer_principal);
        assert_eq!(
            find_orphan_index(deep.iter().rev().map(|(k, v)| (*k, (*v).clone())), &near_key, |_, _| true),
            Some(1)
        );
    }

    #[test]
    fn dedup_heal_accounts_for_trapped_entry_itself() {
        // F-9: uncounted promise of 5, interleaved distinct entry already
        // raised the count to the same promised 5 — healing must still
        // count the trapped entry itself.
        let promise = dedup_promise_value(2, 5);
        assert!(!dedup_is_counted(promise));
        assert_eq!(dedup_counted_total(promise), 5);
        assert_eq!(dedup_log_index(promise), 2);
        // F-44: current==promised is ambiguous (already counted, or a
        // different entry filled the promised slot after a trap before
        // the increment) — heal must never undercount this entry, so
        // it goes to current+1 (at most one over in the already-counted
        // case, the fail-safe direction for the quota cap).
        assert_eq!(healed_reviewer_count(5, promise), 6, "F-44: interleave-filled promised slot must still count this entry");
        assert_eq!(healed_reviewer_count(4, promise), 5);
        assert_eq!(healed_reviewer_count(3, promise), 5);
        // COUNTED entries and legacy zero-promise values are no-ops.
        let counted = dedup_packed_value(2, 5);
        assert!(dedup_is_counted(counted));
        assert_eq!(healed_reviewer_count(5, counted), 5);
        assert_eq!(healed_reviewer_count(3, counted), 5);
        assert_eq!(healed_reviewer_count(5, 2), 5);
    }

    #[test]
    fn prune_corrupt_tail_dedup_bounded_by_removed_entries() {
        // F-70: DEDUP pruning must follow the removed corrupt LOG
        // entries (recomputed keys), not filter the whole DEDUP map;
        // kept entries' promises survive.
        reset_test_state();
        let e0 = record_at(0, 100, genesis_root());
        let mut e1 = record_at(1, 101, root_of(&e0));
        let e2 = record_at(2, 102, root_of(&e0));
        let key0 = dedup_key(&entry_input(&e0), &e0.attested_by);
        let key1 = dedup_key(&entry_input(&e1), &e1.attested_by);
        let key2 = dedup_key(&entry_input(&e2), &e2.attested_by);
        e1.log_index = 99; // corrupt (index mismatch), fields intact
        let root0 = root_of(&e0);
        LOG.with(|l| {
            let mut l = l.borrow_mut();
            let _ = l.insert(0, e0);
            let _ = l.insert(1, e1);
            let _ = l.insert(2, e2);
        });
        DEDUP.with(|d| {
            let mut d = d.borrow_mut();
            let _ = d.insert(key0.clone(), dedup_packed_value(0, 1));
            let _ = d.insert(key1.clone(), dedup_packed_value(1, 1));
            let _ = d.insert(key2.clone(), dedup_packed_value(2, 1));
        });
        prune_corrupt_tail_beyond(Some(0), root0);
        assert!(LOG.with(|l| l.borrow().get(&1)).is_none(), "corrupt tail pruned");
        assert!(LOG.with(|l| l.borrow().get(&2)).is_some(), "non-corrupt entry kept");
        assert!(DEDUP.with(|d| d.borrow().get(&key1)).is_none(), "pruned entry's promise removed");
        assert!(DEDUP.with(|d| d.borrow().get(&key0)).is_some(), "kept entry's promise survives");
        assert!(DEDUP.with(|d| d.borrow().get(&key2)).is_some(), "non-corrupt entry's promise survives");
    }

    #[test]
    fn prune_torn_sentinel_tail_removes_stale_dedup_promise() {
        // F-43: a torn record decodes to the sentinel, whose recomputed
        // dedup key misses the original — the stale promise for the
        // pruned index must still be removed (by packed index), or
        // resubmission fails revalidation as Transient forever.
        reset_test_state();
        let e0 = record_at(0, 100, genesis_root());
        let e1 = record_at(1, 101, root_of(&e0));
        let key1 = dedup_key(&entry_input(&e1), &e1.attested_by);
        let mut sentinel = e1.clone();
        sentinel.log_index = u64::MAX;
        sentinel.repo = "<corrupt-record>".to_string();
        sentinel.commit_sha = String::new();
        sentinel.reviewer_principal = String::new();
        sentinel.score = String::new();
        sentinel.verdict = String::new();
        sentinel.findings_hash = String::new();
        sentinel.ci_run_id = String::new();
        sentinel.attested_by = String::new();
        LOG.with(|l| {
            let mut l = l.borrow_mut();
            let _ = l.insert(0, e0);
            let _ = l.insert(1, sentinel);
        });
        DEDUP.with(|d| {
            let _ = d.borrow_mut().insert(key1.clone(), dedup_packed_value(1, 1));
        });
        prune_corrupt_tail_beyond(Some(0), root_of(&LOG.with(|l| l.borrow().get(&0).unwrap())));
        assert!(LOG.with(|l| l.borrow().get(&1)).is_none(), "torn tail pruned");
        assert!(DEDUP.with(|d| d.borrow().get(&key1)).is_none(), "F-43: stale promise for pruned index removed");
    }

    #[test]
    fn checkpoint_bounded_validation_and_window_fail_closed() {
        // F-10: forward-from-genesis anchor validates within the window,
        // checkpoint-covered entries validate via successor/root checks,
        // and entries beyond one window from the anchor fail closed.
        let mut entries: Vec<Attestation> = Vec::new();
        let mut prev = genesis_root();
        for i in 0..=(MAX_SCAN_PER_CALL + 5) {
            let e = record_at(i, 100 + i, prev);
            prev = root_of(&e);
            entries.push(e);
        }
        let stored: std::collections::HashMap<u64, Attestation> =
            entries.iter().map(|e| (e.log_index, e.clone())).collect();
        let at = |i: u64| stored.get(&i).cloned();
        let tip = MAX_SCAN_PER_CALL + 5;
        assert!(!valid_from_anchor(tip, &entries[tip as usize], 0, genesis_root(), at));
        assert!(valid_from_anchor(3, &entries[3], 0, genesis_root(), at));
        // Anchor past idx: idx is checkpointed tip / links to successor.
        assert!(valid_from_anchor(3, &entries[3], 4, root_of(&entries[3]), at));
        assert!(valid_from_anchor(2, &entries[2], 4, root_of(&entries[3]), at));
        let mut tampered = entries[2].clone();
        tampered.score = "5/5".to_string();
        assert!(!valid_from_anchor(2, &tampered, 4, root_of(&entries[3]), at));
        // F-14: tampered entry + tampered successor (prev_hash retargeted
        // to the tampered hash) still cannot reach the anchor root.
        let bad2 = record_at(2, 999, root_of(&entries[1]));
        let bad3 = record_at(3, 1000, root_of(&bad2));
        let stored2: std::collections::HashMap<u64, Attestation> =
            [(2u64, bad2.clone()), (3u64, bad3.clone())].into_iter().collect();
        assert!(!valid_from_anchor(2, &bad2, 4, root_of(&entries[3]), |i| stored2.get(&i).cloned()));
        // F-16/F-21: anonymous/unparseable callers are never controllers;
        // dedup packing rejects wrapping indices/totals.
        assert!(!controller_gate_allows("2vxsx-fae", true));
        assert!(!controller_gate_allows("not-a-principal", true));
        assert!(!controller_gate_allows("aaaaa-aa", true), "F-4: management canister never passes the controller gate");
        assert!(!dedup_packable(1u64 << 32, 1));
        assert!(!dedup_packable(1, 1u64 << 31));
        assert!(dedup_packable((1u64 << 32) - 1, (1u64 << 31) - 1));
    }

    #[test]
    fn orphan_tip_entry_matches_dedup_key() {
        // F-3: the retry of a trapped-after-LOG attempt must recognize
        // the orphaned tip entry by its dedup key, not re-append it.
        let e0 = record_at(0, 100, genesis_root());
        let key = dedup_key(&sample(), &sample().reviewer_principal);
        assert!(entry_matches_dedup_key(&e0, &key));
        let mut tampered = e0.clone();
        tampered.score = "5/5".to_string();
        assert!(!entry_matches_dedup_key(&tampered, &key));
        let mut sentinel = e0.clone();
        sentinel.log_index = u64::MAX;
        assert!(!entry_matches_dedup_key(&sentinel, &key));
    }

    // ---- F-26: end-to-end attest path against the stable structures ----
    const DEPLOYER: &str = "ryjl3-tyaaa-aaaaa-aaaba-cai";

    /// F-37: libtest reuses worker threads, so thread-local stable
    /// structures must not leak planted entries/counts between tests.
    /// `plant` preserves ALLOWLIST/CONTROLLERS (tests seed them before
    /// planting); `bootstrap_reviewer` and direct-seed tests call the
    /// full reset first.
    fn reset_test_state() {
        fn clear_keys<K: Clone>(keys: Vec<K>, mut remove: impl FnMut(K)) {
            for k in keys {
                remove(k);
            }
        }
        LOG.with(|l| {
            let keys: Vec<u64> = l.borrow().iter().map(|(k, _)| k).collect();
            clear_keys(keys, |k| {
                l.borrow_mut().remove(&k);
            });
        });
        DEDUP.with(|l| {
            let keys: Vec<String> = l.borrow().iter().map(|(k, _)| k.clone()).collect();
            clear_keys(keys, |k| {
                l.borrow_mut().remove(&k);
            });
        });
        REVIEWER_COUNTS.with(|l| {
            let keys: Vec<String> = l.borrow().iter().map(|(k, _)| k.clone()).collect();
            clear_keys(keys, |k| {
                l.borrow_mut().remove(&k);
            });
        });
        ALLOWLIST.with(|l| {
            let keys: Vec<String> = l.borrow().iter().map(|(k, _)| k.clone()).collect();
            clear_keys(keys, |k| {
                l.borrow_mut().remove(&k);
            });
        });
        CONTROLLERS.with(|l| {
            let keys: Vec<String> = l.borrow().iter().map(|(k, _)| k.clone()).collect();
            clear_keys(keys, |k| {
                l.borrow_mut().remove(&k);
            });
        });
        ROOT.with(|r| {
            let _ = r.borrow_mut().set(genesis_root().to_vec());
        });
        COUNT.with(|c| {
            let _ = c.borrow_mut().set(0);
        });
        CHECKPOINT.with(|c| {
            let _ = c.borrow_mut().set(genesis_checkpoint_bytes());
        });
        CERTIFIED.with(|l| {
            let keys: Vec<u64> = l.borrow().iter().map(|(k, _)| k).collect();
            clear_keys(keys, |k| {
                l.borrow_mut().remove(&k);
            });
        });
    }

    fn bootstrap_reviewer(reviewer: &str) {
        reset_test_state();
        // F-18: init seeds controllers ONLY from the explicit argument.
        let p = Principal::from_text(DEPLOYER).unwrap();
        assert_eq!(derive_init_controllers(&[p]).unwrap(), vec![DEPLOYER.to_string()]);
        assert!(derive_init_controllers(&[]).is_err(), "empty explicit controllers must fail install");
        assert!(derive_init_controllers(&[Principal::anonymous()]).is_err());
        assert!(
            derive_init_controllers(&[Principal::from_text("aaaaa-aa").unwrap()]).is_err(),
            "management canister (init caller) can never authenticate as controller"
        );
        for c in derive_init_controllers(&[p]).unwrap() {
            CONTROLLERS.with(|m| { let _ = m.borrow_mut().insert(c, true); });
        }
        assert!(set_reviewer_allowed_as(DEPLOYER, reviewer, true).is_ok());
        assert!(set_reviewer_allowed_as(reviewer, reviewer, true).is_err());
        // F-27: management principal rejected on allow and delist paths.
        assert!(set_reviewer_allowed_as(DEPLOYER, "aaaaa-aa", true).is_err(), "management principal cannot be allowlisted");
        assert!(set_reviewer_allowed_as(DEPLOYER, "aaaaa-aa", false).is_err(), "management principal rejected on removal path too");
        assert!(!is_reviewer_allowed("aaaaa-aa".to_string()), "no dead allowlist entry for management principal");
    }

    fn reviewer_count_of(p: &str) -> u64 {
        REVIEWER_COUNTS.with(|m| m.borrow().get(p).unwrap_or(0))
    }

    fn assert_attest_panics(input: AttestationInput, caller: &str, needle: &str) {
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            attest_with_caller(input, caller, 1_700_000_000)
        }));
        let err = r.expect_err("attest must trap");
        let msg = err.downcast_ref::<String>().cloned()
            .unwrap_or_else(|| err.downcast_ref::<&str>().map(|s| s.to_string()).unwrap_or_default());
        assert!(msg.contains(needle), "panic {msg:?} must contain {needle:?}");
    }

    fn with_ci(ci: &str) -> AttestationInput {
        let mut i = sample();
        i.ci_run_id = ci.to_string();
        i
    }

    fn record_ci(idx: u64, ts: u64, prev_root: [u8; 32], ci: &str) -> Attestation {
        let input = with_ci(ci);
        let by = input.reviewer_principal.clone();
        let prev_hash = hex::encode(prev_root);
        let h = chain_hash(&prev_root, &prev_hash, idx, &input, ts, &by);
        Attestation::from_input(&input, idx, ts, by, prev_hash, hex::encode(h))
    }

    fn plant(entries: &[(u64, Attestation)], root: [u8; 32], count: u64) {
        // F-37: start each planted fixture from a clean log/dedup/quota
        // slate (allowlist/controllers preserved: some tests seed them
        // before planting).
        LOG.with(|l| {
            let keys: Vec<u64> = l.borrow().iter().map(|(k, _)| k).collect();
            for k in keys {
                l.borrow_mut().remove(&k);
            }
        });
        DEDUP.with(|l| {
            let keys: Vec<String> = l.borrow().iter().map(|(k, _)| k.clone()).collect();
            for k in keys {
                l.borrow_mut().remove(&k);
            }
        });
        REVIEWER_COUNTS.with(|l| {
            let keys: Vec<String> = l.borrow().iter().map(|(k, _)| k.clone()).collect();
            for k in keys {
                l.borrow_mut().remove(&k);
            }
        });
        let _ = CHECKPOINT.with(|c| c.borrow_mut().set(genesis_checkpoint_bytes()));
        CERTIFIED.with(|l| {
            let keys: Vec<u64> = l.borrow().iter().map(|(k, _)| k).collect();
            for k in keys {
                l.borrow_mut().remove(&k);
            }
        });
        for (k, v) in entries {
            LOG.with(|l| l.borrow_mut().insert(*k, v.clone()).expect("plant"));
        }
        ROOT.with(|r| r.borrow_mut().set(root.to_vec()).expect("plant root"));
        COUNT.with(|c| c.borrow_mut().set(count).expect("plant count"));
    }

    #[test]
    fn chain_snapshot_pairs_count_and_root_from_one_state() {
        // F-28: root-only rewrite at the same count (reconcile/fork) is
        // the case a count re-read around a separate log_root query
        // cannot detect; the single-call snapshot must surface the new
        // root paired with that same count, never a stale pairing.
        let e0 = record_ci(0, 100, genesis_root(), "snap");
        plant(&[(0, e0.clone())], root_of(&e0), 1);
        assert_eq!(chain_snapshot(), (1, e0.entry_hash.clone()));
        assert_eq!(chain_snapshot(), (count(), log_root()));
        let fork_root = [7u8; 32];
        plant(&[], fork_root, 1);
        // F-44: empty LOG => effective tip 0, even though the planted
        // COUNT cell is 1; snapshot pairs effective_count() with ROOT,
        // never the COUNT cell, so it diverges from (count(), log_root()).
        assert_eq!(chain_snapshot(), (0, hex::encode(fork_root)));
        assert_eq!(chain_snapshot(), (effective_count(), log_root()));
        assert_eq!(count(), 1);
    }

    #[test]
    fn attest_e2e_append_dedup_checkpoint_and_gate_order() {
        let reviewer = sample().reviewer_principal.clone();
        bootstrap_reviewer(&reviewer);
        assert_eq!(attest_with_caller(sample(), &reviewer, 100), 0);
        assert_eq!(count(), 1);
        let e0 = get_attestation(0).unwrap();
        assert_eq!(e0.attested_by, reviewer);
        assert_eq!(e0.reviewer_principal, reviewer);
        assert_eq!(log_root(), e0.entry_hash);
        assert_eq!(checkpoint_anchor(), (1, root_of(&e0)), "checkpoint advances on write");
        assert_eq!(attest_with_caller(with_ci("second"), &reviewer, 200), 1);
        assert_eq!(checkpoint_anchor().0, 2);
        // Idempotent resubmission: same index, no quota consumed.
        assert_eq!(attest_with_caller(sample(), &reviewer, 300), 0);
        assert_eq!(count(), 2);
        assert_eq!(reviewer_count_of(&reviewer), 2);
        // F-97: gate precedes dedup — delisted reviewer cannot resubmit.
        assert!(set_reviewer_allowed_as(DEPLOYER, &reviewer, false).is_ok());
        assert_attest_panics(sample(), &reviewer, "not on the allowlist");
        assert_eq!(count(), 2);
    }

    #[test]
    fn attest_e2e_buried_orphan_adoption_and_quota() {
        let reviewer = sample().reviewer_principal.clone();
        bootstrap_reviewer(&reviewer);
        let e0 = record_ci(0, 100, genesis_root(), "orphan");
        let e1 = record_ci(1, 200, root_of(&e0), "later");
        plant(&[(0, e0.clone()), (1, e1.clone())], root_of(&e1), 2);
        // Trap after LOG/ROOT/COUNT but before DEDUP: retry adopts idx 0.
        assert_eq!(attest_with_caller(with_ci("orphan"), &reviewer, 300), 0);
        assert_eq!(count(), 2);
        assert_eq!(reviewer_count_of(&reviewer), 1);
        let key = dedup_key(&with_ci("orphan"), &reviewer);
        let packed = DEDUP.with(|d| d.borrow().get(&key)).unwrap();
        assert!(dedup_is_counted(packed) && dedup_log_index(packed) == 0);
        assert_eq!(attest_with_caller(with_ci("orphan"), &reviewer, 400), 0);
        assert_eq!(reviewer_count_of(&reviewer), 1);
    }

    #[test]
    fn attest_e2e_orphan_adoption_respects_quota() {
        let reviewer = sample().reviewer_principal.clone();
        ALLOWLIST.with(|a| a.borrow_mut().insert(reviewer.clone(), true).expect("allow"));
        let e0 = record_ci(0, 100, genesis_root(), "orphan-q");
        plant(&[(0, e0.clone())], root_of(&e0), 1);
        REVIEWER_COUNTS.with(|m| m.borrow_mut().insert(reviewer.clone(), MAX_ATTESTATIONS_PER_REVIEWER).expect("quota"));
        assert_attest_panics(with_ci("orphan-q"), &reviewer, "reviewer quota exceeded");
    }

    #[test]
    fn attest_e2e_dedup_healing_and_stale_revalidation() {
        let reviewer = sample().reviewer_principal.clone();
        bootstrap_reviewer(&reviewer);
        assert_eq!(attest_with_caller(sample(), &reviewer, 100), 0);
        let key = dedup_key(&sample(), &reviewer);
        // Simulate trap between DEDUP promise and REVIEWER_COUNTS increment.
        DEDUP.with(|d| d.borrow_mut().insert(key.clone(), dedup_promise_value(0, 1)).expect("promise"));
        REVIEWER_COUNTS.with(|m| m.borrow_mut().insert(reviewer.clone(), 0).expect("zero"));
        assert_eq!(attest_with_caller(sample(), &reviewer, 200), 0);
        assert_eq!(reviewer_count_of(&reviewer), 1, "healed exactly once");
        let packed = DEDUP.with(|d| d.borrow().get(&key)).unwrap();
        assert!(dedup_is_counted(packed));
        assert_eq!(attest_with_caller(sample(), &reviewer, 300), 0);
        assert_eq!(reviewer_count_of(&reviewer), 1);
    }

    #[test]
    fn attest_e2e_dedup_hit_traps_on_corrupt_entry() {
        let reviewer = sample().reviewer_principal.clone();
        bootstrap_reviewer(&reviewer);
        assert_eq!(attest_with_caller(sample(), &reviewer, 100), 0);
        let mut bad = get_attestation(0).unwrap();
        bad.score = "5/5".to_string();
        LOG.with(|l| l.borrow_mut().insert(0, bad).expect("tamper"));
        assert_attest_panics(sample(), &reviewer, "failed revalidation");
    }

    #[test]
    fn attest_e2e_dedup_hit_traps_on_self_consistent_tamper() {
        // F-4: timestamp is not in the dedup key, so tampering it and
        // recomputing entry_hash yields a self-valid, key-matching
        // entry — it must still trap (not tied to anchor/ROOT).
        let reviewer = sample().reviewer_principal.clone();
        bootstrap_reviewer(&reviewer);
        assert_eq!(attest_with_caller(sample(), &reviewer, 100), 0);
        let mut bad = get_attestation(0).unwrap();
        bad.timestamp = 999;
        let h = chain_hash(&genesis_root(), &bad.prev_hash, 0, &entry_input(&bad), 999, &bad.attested_by);
        bad.entry_hash = hex::encode(h);
        assert!(stored_entry_self_valid(0, &bad), "tamper is self-consistent by construction");
        LOG.with(|l| l.borrow_mut().insert(0, bad).expect("tamper"));
        assert_attest_panics(sample(), &reviewer, "failed revalidation");
    }

    #[test]
    fn corrupt_attestation_is_distinguishable_from_absent() {
        // F-9: sentinel at key 1 is hidden by get_attestation but
        // reported by is_corrupt_attestation; absent index is neither.
        reset_test_state();
        let e0 = record_ci(0, 100, genesis_root(), "corr-a");
        plant(&[(0, e0.clone())], root_of(&e0), 2);
        let mut sentinel = e0.clone();
        sentinel.log_index = u64::MAX;
        LOG.with(|l| l.borrow_mut().insert(1, sentinel).expect("plant sentinel"));
        assert!(get_attestation(1).is_none());
        assert!(is_corrupt_attestation(1));
        assert!(!is_corrupt_attestation(0));
        assert!(!is_corrupt_attestation(99));
    }

    #[test]
    fn attest_e2e_quota_and_global_cap_trap() {
        reset_test_state();
        let reviewer = sample().reviewer_principal.clone();
        ALLOWLIST.with(|a| a.borrow_mut().insert(reviewer.clone(), true).expect("allow"));
        REVIEWER_COUNTS.with(|m| m.borrow_mut().insert(reviewer.clone(), MAX_ATTESTATIONS_PER_REVIEWER).expect("quota"));
        assert_attest_panics(sample(), &reviewer, "reviewer quota exceeded");
        assert_eq!(count(), 0);
    }

    #[test]
    fn attest_e2e_global_cap_trap() {
        let reviewer = sample().reviewer_principal.clone();
        ALLOWLIST.with(|a| a.borrow_mut().insert(reviewer.clone(), true).expect("allow"));
        // F-45: reconciled tip at the cap — predecessor at MAX-2 chained
        // to the far entry at MAX-1, checkpoint at (MAX-1, pred_root),
        // ROOT = far root — so reconcile succeeds and the cap check fires.
        let pred = record_ci(MAX_TOTAL_ATTESTATIONS - 2, 100, [9u8; 32], "cap-pred");
        let far = record_ci(MAX_TOTAL_ATTESTATIONS - 1, 101, root_of(&pred), "cap-fixture");
        plant(
            &[(MAX_TOTAL_ATTESTATIONS - 2, pred.clone()), (MAX_TOTAL_ATTESTATIONS - 1, far.clone())],
            root_of(&far),
            MAX_TOTAL_ATTESTATIONS,
        );
        store_checkpoint(MAX_TOTAL_ATTESTATIONS - 1, root_of(&pred));
        assert_attest_panics(sample(), &reviewer, "global attestation cap");
        assert_eq!(count(), MAX_TOTAL_ATTESTATIONS);
    }

    #[test]
    fn bounded_window_tied_requires_tip_or_anchor() {
        // F-31 pure table: genesis anchor alone never ties a window.
        let root = [7u8; 32];
        let anchor = [9u8; 32];
        assert!(!bounded_window_tied(2, false, 0, root, genesis_root(), root, true));
        assert!(bounded_window_tied(3, true, 0, root, genesis_root(), root, false));
        assert!(!bounded_window_tied(3, true, 0, root, genesis_root(), anchor, false));
        assert!(bounded_window_tied(2, false, 2, anchor, anchor, root, false));
        assert!(bounded_window_tied(2, false, 5, root, anchor, root, true));
        assert!(!bounded_window_tied(2, false, 5, root, anchor, root, false));
    }

    #[test]
    fn bounded_window_rejects_genesis_fork_but_accepts_tip() {
        // F-31: stored window [0,2) matches caller root, but with the
        // checkpoint at genesis and tip beyond the window it must not
        // certify; at the tip (ROOT cell) it verifies.
        reset_test_state();
        let e0 = record_ci(0, 100, genesis_root(), "tw-a");
        let e1 = record_ci(1, 200, root_of(&e0), "tw-b");
        let e2 = record_ci(2, 300, root_of(&e1), "tw-c");
        plant(&[(0, e0.clone()), (1, e1.clone())], root_of(&e2), 3);
        // F-3: verify is read-only w.r.t. CHECKPOINT — an intermediate
        // genesis window must NOT tie by walking the anchor over it
        // (and must not persist that walk); it fails closed until a
        // write advances the anchor.
        // F-33: an explicit-root window recomputing genesis->root passes
        // as a window proof (canonical membership needs chaining to a
        // tip window); empty root without a tip/anchor tie fails closed.
        assert!(!chain_window(0, 2, &e1.entry_hash), "F-39: explicit root alone untied (genesis anchor, tip beyond window) fails closed");
        assert!(!chain_window(0, 2, ""), "empty root untied mid-log fails closed");
        assert_eq!(checkpoint_anchor(), (0, genesis_root()), "verify must not persist checkpoint");
        assert!(!chain_window(0, 2, &"f".repeat(64)));
        plant(&[(0, e0.clone()), (1, e1.clone())], root_of(&e1), 2);
        assert!(chain_window(0, 2, &e1.entry_hash));
        assert!(chain_window(0, 2, ""));
    }

    #[test]
    fn forged_genesis_prefix_rejected_when_genesis_certified() {
        // F-19/F-20: a self-consistent forged genesis prefix whose
        // recomputed window matches a caller-supplied root must not
        // certify when the stored genesis entry mismatches its
        // persisted certification — genesis is tied to entry 0.
        reset_test_state();
        let e0 = record_ci(0, 100, genesis_root(), "gen-a");
        let e1 = record_ci(1, 200, root_of(&e0), "gen-b");
        let tip = root_of(&e1);
        plant(&[(0, e0.clone()), (1, e1)], tip, 2);
        certify_entry(0, root_of(&e0));
        let f0 = record_ci(0, 999, genesis_root(), "fork-a");
        let f1 = record_ci(1, 1000, root_of(&f0), "fork-b");
        LOG.with(|l| {
            l.borrow_mut().insert(0, f0.clone()).expect("forge0");
            l.borrow_mut().insert(1, f1.clone()).expect("forge1");
        });
        assert!(stored_entry_self_valid(0, &f0), "forged genesis is self-consistent");
        assert_eq!(prev_root_for(0, false), None, "forged genesis mismatches certification");
        assert!(!chain_window(0, 2, &f1.entry_hash));
        assert!(!verify_attestation_range(0, 2, f1.entry_hash.clone()));
        assert!(!verify_attestation_bounded(0, f0.findings_hash.clone(), 2, f1.entry_hash.clone()));
    }

    #[test]
    fn corrupt_tip_blocks_tip_certification() {
        // F-30 (canister): corrupt record at the raw tip (key 2) is
        // skipped by `log_tip`, so `effective_count()` is still 2 and
        // window [0,2) reaches ROOT — but it must not certify as tip.
        reset_test_state();
        let e0 = record_ci(0, 100, genesis_root(), "ct-a");
        let e1 = record_ci(1, 200, root_of(&e0), "ct-b");
        let mut corrupt = e1.clone();
        corrupt.log_index = u64::MAX;
        plant(&[(0, e0.clone()), (1, e1.clone()), (2, corrupt)], root_of(&e1), 2);
        // F-2 (round-2): effective bound counts the RAW corrupt tip.
        assert_eq!(effective_count(), 3);
        assert!(!tip_end_is_clean(3), "corrupt raw tip is never clean");
        // F-40: window [0,2) is the logically reconciled tip (ROOT=root1).
        assert!(tip_end_is_clean(2), "last valid entry is the clean tip at corrupt raw tip");
        assert_eq!(effective_end_root(2, ""), e1.entry_hash);
        assert!(chain_window(0, 2, &e1.entry_hash));
        assert!(chain_window(0, 2, ""));
        assert!(chain_certified(0));
        // F-3: snapshot pairs the CLEAN tip (2) with ROOT, not the raw
        // corrupt-inclusive effective count (3), so outbox and canister
        // verify agree on the same tip.
        assert_eq!(chain_snapshot(), (2, e1.entry_hash.clone()));
        // Write-path reconcile prunes the corrupt record for real.
        assert!(reconcile_state().is_some());
        assert_eq!(raw_log_tip(), Some(1));
        assert_eq!(effective_count(), 2);
        assert_eq!(count(), 2);
        assert!(!is_corrupt_attestation(2));
        // F-32: ROOT naming the lost corrupt entry does NOT rewind to
        // the valid tip — a corrupt record carries no proof the valid
        // tip was its predecessor, so the same shape (walked fork tip
        // + corrupt tail) would redefine ROOT. Fail closed instead;
        // only the derived==ROOT case above prunes.
        let reviewer = sample().reviewer_principal.clone();
        bootstrap_reviewer(&reviewer);
        assert_eq!(attest_with_caller(with_ci("ct-a"), &reviewer, 100), 0);
        assert_eq!(attest_with_caller(with_ci("ct-b"), &reviewer, 200), 1);
        let a1 = get_attestation(1).unwrap();
        let lost2 = record_ci(2, 300, root_of(&a1), "ct-c");
        let mut corrupt2 = lost2.clone();
        corrupt2.log_index = u64::MAX;
        let a0 = get_attestation(0).unwrap();
        plant(&[(0, a0), (1, a1.clone()), (2, corrupt2)], root_of(&lost2), 3);
        assert!(!chain_certified(1), "ROOT naming lost corrupt entry fails closed pre-reconcile");
        assert!(reconcile_state().is_none(), "F-32: no ROOT tie, no corrupt-tail rewind");
        assert_eq!(log_root(), root_of(&lost2), "ROOT must not be rewritten to the walked tip");
        assert_attest_panics(with_ci("ct-c"), &reviewer, "reconcile inconclusive");
    }

    #[test]
    fn orphan_tip_effective_count_and_snapshot_signal() {
        // F-32: COUNT lags at 1 while LOG/ROOT hold the orphan tip;
        // snapshot surfaces effective 2 (visible lag) and verify judges
        // the orphan against the same effective tip as the scans.
        reset_test_state();
        let e0 = record_ci(0, 100, genesis_root(), "orph-a");
        let e1 = record_ci(1, 200, root_of(&e0), "orph-b");
        plant(&[(0, e0), (1, e1.clone())], root_of(&e1), 1);
        assert_eq!(count(), 1);
        assert_eq!(effective_count(), 2);
        // F-14/F-32: snapshot reports the effective tip (2) paired with ROOT
        // read in the same execution; 2 > count() (1) signals the lag.
        assert_eq!(chain_snapshot(), (2, e1.entry_hash.clone()));
        assert_eq!(chain_snapshot(), (effective_count(), log_root()));
        assert!(chain_snapshot().0 > count());
        assert!(find_by_pr_page(e1.repo.clone(), e1.pr, 0, 100)
            .iter()
            .any(|a| a.log_index == 1));
        assert!(verify_attestation(1, e1.findings_hash.clone()));
    }

    #[test]
    fn inflated_count_bounded_by_raw_tip() {
        // F-40: COUNT torn to 1000 while LOG tip is 1 must not hide
        // real entries from scans/snapshot (bound is raw LOG tip).
        reset_test_state();
        let e0 = record_ci(0, 100, genesis_root(), "infl-a");
        let e1 = record_ci(1, 200, root_of(&e0), "infl-b");
        plant(&[(0, e0), (1, e1.clone())], root_of(&e1), 1000);
        assert_eq!(count(), 1000);
        assert_eq!(effective_count(), 2, "query bound is raw LOG tip, not inflated COUNT");
        assert_eq!(chain_snapshot().0, 2);
        assert!(find_by_pr(e1.repo.clone(), e1.pr).iter().any(|a| a.log_index == 1));
    }

    #[test]
    fn orphan_adoption_packable_rejects_overflow_totals() {
        // F-33: corrupt totals near 2^31 and indices near 2^32 (incl.
        // saturating u64::MAX) fail visibly before any dedup write.
        assert!(orphan_adoption_packable(0, 0));
        assert!(!orphan_adoption_packable(1u64 << 32, 0));
        assert!(!orphan_adoption_packable(0, (1u64 << 31) - 1));
        assert!(!orphan_adoption_packable(0, u64::MAX));
    }

    #[test]
    fn planted_fork_anchor_not_tied_to_root_is_not_trusted() {
        // F-17: fork predecessor recomputes to the planted anchor root,
        // but the anchor does not tie to the canonical ROOT cell.
        reset_test_state();
        let e0 = record_ci(0, 100, genesis_root(), "canon-a");
        let e1 = record_ci(1, 200, root_of(&e0), "canon-b");
        let f0 = record_ci(0, 999, genesis_root(), "fork-a");
        let f1 = record_ci(1, 1000, root_of(&f0), "fork-b");
        plant(&[(0, e0), (1, e1.clone())], root_of(&e1), 2);
        store_checkpoint(2, root_of(&f1));
        assert_eq!(recomputed_entry_root(&f1), Some(root_of(&f1)));
        assert!(!is_valid_stored_entry(1, &f1), "planted fork anchor must not trust f1");
        assert!(is_valid_stored_entry(1, &e1), "canonical entry still validates from genesis");
        // F-2: LOG itself replaced by a self-consistent genesis fork
        // while ROOT still names the canonical tip — genesis-anchored
        // validity must fail closed, never trust local linkage alone.
        plant(&[(0, f0.clone()), (1, f1.clone())], root_of(&e1), 2);
        assert!(!is_valid_stored_entry(0, &f0), "F-2: genesis fork entry must not validate untied to ROOT");
        assert!(!is_valid_stored_entry(1, &f1), "F-2: genesis fork successor must not validate untied to ROOT");
    }

    #[test]
    fn verify_prev_root_rejects_forked_predecessor_pair() {
        // F-55: a self-consistent fork pair (local linkage only) must not
        // supply a start root on the verify path; the canonical
        // predecessor (genesis-tied to ROOT) still does.
        reset_test_state();
        let e0 = record_ci(0, 100, genesis_root(), "canon-a");
        let e1 = record_ci(1, 200, root_of(&e0), "canon-b");
        let e2 = record_ci(2, 300, root_of(&e1), "canon-c");
        plant(&[(0, e0.clone()), (1, e1.clone()), (2, e2.clone())], root_of(&e2), 3);
        assert_eq!(prev_root_for(2, false), Some(root_of(&e1)), "canonical predecessor anchors");
        let f0 = record_ci(0, 999, genesis_root(), "fork-a");
        let f1 = record_ci(1, 1000, root_of(&f0), "fork-b");
        let f2 = record_ci(2, 1001, root_of(&f1), "fork-c");
        LOG.with(|l| {
            l.borrow_mut().insert(0, f0).expect("forge0");
            l.borrow_mut().insert(1, f1.clone()).expect("forge1");
            l.borrow_mut().insert(2, f2.clone()).expect("forge2");
        });
        assert!(stored_entry_self_valid(1, &f1), "fork predecessor is locally self-consistent");
        assert_eq!(prev_root_for(2, false), None, "F-55: fork predecessor has no trusted-anchor tie");
        assert!(!chain_window(2, 3, &f2.entry_hash), "fork window must not verify from unanchored root");
    }

    #[test]
    fn fork_bridge_and_far_behind_pair_tamper_rejected() {
        // F-40: successor rewritten to bridge a fork anchor to the
        // canonical ROOT hex (stored entry_hash copied from ROOT)
        // must fail the recompute-based tie, unlike the canonical
        // successor which ties.
        reset_test_state();
        let e0 = record_ci(0, 100, genesis_root(), "canon-a");
        let e1 = record_ci(1, 200, root_of(&e0), "canon-b");
        let f0 = record_ci(0, 999, genesis_root(), "fork-a");
        plant(&[(0, e0.clone()), (1, e1.clone())], root_of(&e1), 2);
        store_checkpoint(1, root_of(&e0));
        assert!(anchor_tied_to_root(1, root_of(&e0)), "canonical successor recomputes to ROOT");
        let mut bridged = e1.clone();
        bridged.prev_hash = hex::encode(root_of(&f0));
        // entry_hash left as the canonical ROOT hex: old string-only
        // tie accepted this; recompute must not.
        plant(&[(0, e0.clone()), (1, bridged.clone())], root_of(&e1), 2);
        store_checkpoint(1, root_of(&f0));
        assert!(!anchor_tied_to_root(1, root_of(&f0)), "bridged fork successor must not tie");
        assert!(!dedup_entry_trusted(1, &bridged));
        // F-41: paired tamper far behind the anchor (timestamp is
        // outside the dedup key) is self-valid and links locally,
        // but walking successors to the anchor root rejects it,
        // while the legitimate deep entry still validates.
        let mut chain: Vec<Attestation> = Vec::new();
        let mut prev = genesis_root();
        for i in 0..=130u64 {
            let e = record_at(i, 100 + i, prev);
            prev = root_of(&e);
            chain.push(e);
        }
        let anchor_root = root_of(&chain[119]);
        let good: std::collections::HashMap<u64, Attestation> =
            chain.iter().map(|e| (e.log_index, e.clone())).collect();
        // F-45: beyond one window behind the anchor fails closed (bounded
        // walk); within one window the full successor walk still applies.
        assert!(!valid_from_anchor(0, &chain[0], 120, anchor_root, |i| good.get(&i).cloned()));
        assert!(valid_from_anchor(30, &chain[30], 120, anchor_root, |i| good.get(&i).cloned()));
        let bad0 = record_at(0, 999, genesis_root());
        let bad1 = record_at(1, chain[1].timestamp, root_of(&bad0));
        assert!(stored_entry_self_valid(0, &bad0) && stored_entry_self_valid(1, &bad1));
        let mut bad = good.clone();
        bad.insert(0, bad0.clone());
        bad.insert(1, bad1);
        assert!(!valid_from_anchor(0, &bad0, 120, anchor_root, |i| bad.get(&i).cloned()));
    }

    #[test]
    fn lagging_corrupt_anchor_and_long_log_corrupt_root_recover() {
        // F-28/F-29: 151 canonical entries (beyond one window).
        reset_test_state();
        let mut entries: Vec<(u64, Attestation)> = Vec::new();
        let mut prev = genesis_root();
        for i in 0..=150u64 {
            let e = record_ci(i, 100 + i, prev, &format!("long-{i}"));
            prev = root_of(&e);
            entries.push((i, e));
        }
        let tip_root = prev;
        plant(&entries, tip_root, 151);
        store_checkpoint(10, [9u8; 32]); // lagging corrupt anchor, predecessor is canonical e9
        // F-42: one call advances at most one bounded window from
        // genesis; repeated calls (as separate updates would) inch
        // the remainder and repair the corrupt anchor.
        advance_checkpoint_toward(150);
        assert_eq!(checkpoint_anchor().0, MAX_SCAN_PER_CALL, "one call, one bounded window");
        for _ in 0..10 {
            if checkpoint_anchor().0 > 150 { break; }
            advance_checkpoint_toward(150);
        }
        assert_eq!(checkpoint_anchor(), (151, tip_root), "genesis walk repairs corrupt anchor");
        assert!(is_valid_stored_entry(150, &entries[150].1));
        // F-29: short ROOT on the long log repairs via reconcile.
        plant(&entries, tip_root, 151);
        ROOT.with(|r| { let _ = r.borrow_mut().set(vec![0u8; 3]); });
        assert!(!root_cell_ok());
        // F-15: corrupt-ROOT repair only after a genesis-origin
        // certified walk reaches the tip (bounded windows).
        for _ in 0..10 {
            advance_checkpoint_toward(150);
            if checkpoint_anchor() == (151, tip_root) { break; }
        }
        let found = reconcile_state();
        assert_eq!(found.as_ref().map(|(i, _)| *i), Some(150));
        assert!(root_cell_ok());
        assert_eq!(current_root(), tip_root);
    }

    #[test]
    fn overshooting_corrupt_anchor_is_discarded_by_toward() {
        // F-7 (round-2): anchors at/past tip+1 must not early-return in
        // `advance_checkpoint_toward`; the corrupt cell is discarded and
        // re-walked from genesis instead of failing closed forever.
        reset_test_state();
        let mut entries: Vec<(u64, Attestation)> = Vec::new();
        let mut prev = genesis_root();
        for i in 0..=150u64 {
            let e = record_ci(i, 100 + i, prev, &format!("long-{i}"));
            prev = root_of(&e);
            entries.push((i, e));
        }
        let tip_root = prev;
        for bad_next in [151u64, 200] {
            plant(&entries, tip_root, 151);
            store_checkpoint(bad_next, [9u8; 32]);
            for _ in 0..10 {
                if checkpoint_anchor() == (151, tip_root) { break; }
                advance_checkpoint_toward(150);
            }
            assert_eq!(checkpoint_anchor(), (151, tip_root), "bad_next={bad_next} must be repaired");
            assert!(is_valid_stored_entry(150, &entries[150].1));
        }
        // A valid anchor past `up_to` is untouched (no genesis restart).
        plant(&entries, tip_root, 151);
        store_checkpoint(151, tip_root);
        advance_checkpoint_toward(150);
        assert_eq!(checkpoint_anchor(), (151, tip_root), "valid tip anchor must be a no-op");
    }

    #[test]
    fn attest_fails_closed_on_corrupt_only_log() {
        // F-13: all-corrupt log must not reuse stored_count as a fresh index.
        let reviewer = sample().reviewer_principal.clone();
        bootstrap_reviewer(&reviewer);
        let mut sentinel = record_ci(0, 100, genesis_root(), "corr-only");
        sentinel.log_index = u64::MAX;
        plant(&[(0, sentinel)], genesis_root(), 0);
        assert_attest_panics(sample(), &reviewer, "reconcile inconclusive");
    }

    #[test]
    fn attest_canonicalizes_caller_spelling_for_allowlist() {
        // F-18: uppercase caller spelling hits the canonical allowlist key.
        let reviewer = sample().reviewer_principal.clone();
        bootstrap_reviewer(&reviewer);
        assert_eq!(attest_with_caller(sample(), &reviewer.to_uppercase(), 100), 0);
        assert_eq!(get_attestation(0).unwrap().attested_by, reviewer);
    }

    #[test]
    fn dedup_fallback_rejects_short_root_cell() {
        // F-16: fallback to successors->ROOT requires a full ROOT cell.
        let reviewer = sample().reviewer_principal.clone();
        bootstrap_reviewer(&reviewer);
        assert_eq!(attest_with_caller(sample(), &reviewer, 100), 0);
        let mut bad = get_attestation(0).unwrap();
        bad.timestamp = 999;
        let h = chain_hash(&genesis_root(), &bad.prev_hash, 0, &entry_input(&bad), 999, &bad.attested_by);
        bad.entry_hash = hex::encode(h);
        ROOT.with(|r| { let _ = r.borrow_mut().set(vec![0u8; 3]); });
        assert!(!root_cell_ok());
        assert!(!dedup_entry_trusted(0, &bad));
    }

    #[test]
    fn certified_fork_pair_without_trusted_anchor_not_dedup_trusted() {
        // F-45: advance_checkpoint certifies a self-consistent fork
        // prefix from genesis; without a ROOT-tied trusted anchor
        // covering it, the certified fast path must not ack it on
        // dedup resubmission even when verify rejects the same entry.
        reset_test_state();
        let e0 = record_ci(0, 100, genesis_root(), "canon-a");
        let e1 = record_ci(1, 101, root_of(&e0), "canon-b");
        let f0 = record_ci(0, 999, genesis_root(), "fork-a");
        let f1 = record_ci(1, 1000, root_of(&f0), "fork-b");
        // Canonical ROOT/checkpoint state, forked LOG contents.
        plant(&[(0, e0.clone()), (1, e1.clone())], root_of(&e1), 2);
        store_checkpoint(2, root_of(&e1));
        LOG.with(|l| {
            let mut l = l.borrow_mut();
            let _ = l.insert(0, f0.clone());
            let _ = l.insert(1, f1.clone());
        });
        certify_entry(0, root_of(&f0));
        certify_entry(1, root_of(&f1));
        assert!(stored_entry_self_valid(0, &f0));
        assert!(!dedup_entry_trusted(0, &f0), "F-45: certified fork entry untied to ROOT must not ack on dedup");
        assert!(!verify_attestation(0, f0.findings_hash.clone()));
    }

    #[test]
    fn long_log_orphan_after_log_before_root_reconciles_and_adopts() {
        let reviewer = sample().reviewer_principal.clone();
        bootstrap_reviewer(&reviewer);
        let mut entries: Vec<(u64, Attestation)> = Vec::new();
        let mut prev = genesis_root();
        for i in 0..=250u64 {
            let ci = if i == 250 { "orphan-tip".to_string() } else { format!("long-{i}") };
            let e = record_ci(i, 100 + i, prev, &ci);
            prev = root_of(&e);
            entries.push((i, e));
        }
        let orphan_root = prev;
        let pred_root = root_of(&entries[249].1);
        // Trap after LOG insert, before ROOT/CWD writes: COUNT and
        // ROOT still name the predecessor, checkpoint is pre-orphan.
        plant(&entries, pred_root, 250);
        store_checkpoint(250, pred_root);
        assert_eq!(attest_with_caller(with_ci("orphan-tip"), &reviewer, 9999), 250);
        assert_eq!(count(), 251);
        assert_eq!(current_root(), orphan_root);
    }

    #[test]
    fn long_log_historical_windows_and_deep_dedup() {
        let reviewer = sample().reviewer_principal.clone();
        bootstrap_reviewer(&reviewer);
        let mut entries: Vec<(u64, Attestation)> = Vec::new();
        let mut prev = genesis_root();
        for i in 0..=250u64 {
            let ci = if i == 0 { "deep".to_string() } else { format!("long-{i}") };
            let e = record_ci(i, 100 + i, prev, &ci);
            prev = root_of(&e);
            entries.push((i, e));
        }
        let tip_root = prev;
        plant(&entries, tip_root, 251);
        // F-16: genesis-origin checkpoint walk certifies every entry.
        for _ in 0..10 {
            advance_checkpoint_toward(250);
            if checkpoint_anchor().0 > 250 { break; }
        }
        assert_eq!(checkpoint_anchor(), (251, tip_root));
        // Historical windows within one window of the anchor/tip chain
        // on a healthy long log; a window ending farther than one window
        // behind the tip anchor fails closed (F-45: no unbounded
        // successor walk to the anchor in one call).
        // F-33: explicit-root windows chain on a long log regardless
        // of anchor distance; empty-root tip window ties to ROOT.
        assert!(chain_window(0, 100, &entries[99].1.entry_hash), "F-13: deep window ties via certification under ROOT-tied anchor");
        assert!(chain_window(100, 200, &entries[199].1.entry_hash), "forward-walk ties to anchor within one window");
        assert!(chain_window(200, 251, ""));
        // F-51: composed windows verify a >200-behind-tip entry end-to-end:
        // intermediate exact-root windows chained to the tip-tied final one.
        assert!(verify_attestation_range(0, 100, entries[99].1.entry_hash.clone()), "F-51: composed intermediate window");
        assert!(verify_attestation_range(100, 200, entries[199].1.entry_hash.clone()));
        assert!(verify_attestation_range(200, 251, String::new()), "F-51: composed tip window ties to ROOT");
        assert!(!verify_attestation_range(0, 100, "f".repeat(64)), "F-51: wrong end root fails composed window");
        assert!(verify_attestation_bounded(0, entries[0].1.findings_hash.clone(), 100, entries[99].1.entry_hash.clone()), "F-51: deep bounded first window composes");
        // F-28: deep dedup >100 entries behind the anchor cannot be
        // revalidated within one bounded walk — fails closed instead
        // of an O(n) recompute (outbox retries near the tip still ack).
        let key = dedup_key(&with_ci("deep"), &reviewer);
        DEDUP.with(|d| d.borrow_mut().insert(key.clone(), dedup_packed_value(0, 1)).expect("dedup"));
        REVIEWER_COUNTS.with(|m| m.borrow_mut().insert(reviewer.clone(), 251).expect("quota"));
        // F-16: certified deep dedup re-acks O(1) (no permanent trap).
        assert_eq!(attest_with_caller(with_ci("deep"), &reviewer, 1_700_000_000), 0, "deep certified dedup must re-ack");
        assert_eq!(count(), 251);
        // A self-consistent tamper of the deep entry breaks the
        // successor link and must still trap on revalidation.
        let mut bad = entries[0].1.clone();
        bad.score = "5/5".to_string();
        let h = chain_hash(&genesis_root(), &bad.prev_hash, 0, &entry_input(&bad), bad.timestamp, &bad.attested_by);
        bad.entry_hash = hex::encode(h);
        LOG.with(|l| l.borrow_mut().insert(0, bad).expect("tamper"));
        assert_attest_panics(with_ci("deep"), &reviewer, "failed revalidation");
    }

    #[test]
    fn deep_dedup_pair_tamper_and_lagging_anchor_verify() {
        // F-18/F-15/F-23: 151 entries, anchor at tip. A self-consistent
        // tamper of entries 0+1 must fail dedup trust and verify,
        // while the legit deep entry passes both; with the anchor
        // lagging at 10, historical windows still pass (F-46).
        reset_test_state();
        let mut entries: Vec<(u64, Attestation)> = Vec::new();
        let mut prev = genesis_root();
        for i in 0..=150u64 {
            let e = record_ci(i, 100 + i, prev, &format!("long-{i}"));
            prev = root_of(&e);
            entries.push((i, e));
        }
        let tip_root = prev;
        plant(&entries, tip_root, 151);
        for _ in 0..10 {
            advance_checkpoint_toward(150);
            if checkpoint_anchor().0 > 150 { break; }
        }
        assert_eq!(checkpoint_anchor(), (151, tip_root));
        // F-16: certified deep entries trust/verify O(1) in one call.
        assert!(dedup_entry_trusted(0, &entries[0].1), "deep certified dedup trusts");
        assert!(verify_attestation(0, entries[0].1.findings_hash.clone()), "deep certified verify passes");
        let bad0 = record_ci(0, 999, genesis_root(), "long-0");
        let bad1 = record_ci(1, 1001, root_of(&bad0), "long-1");
        assert!(stored_entry_self_valid(0, &bad0) && stored_entry_self_valid(1, &bad1));
        LOG.with(|l| {
            l.borrow_mut().insert(0, bad0.clone()).expect("tamper0");
            l.borrow_mut().insert(1, bad1).expect("tamper1");
        });
        assert!(!dedup_entry_trusted(0, &bad0), "pair tamper must not ack on dedup");
        assert!(!verify_attestation(0, bad0.findings_hash.clone()));
        plant(&entries, tip_root, 151);
        store_checkpoint(10, root_of(&entries[9].1));
        assert!(chain_window(50, 150, &entries[149].1.entry_hash), "window ahead of lagging anchor ties");
        assert!(!chain_window(50, 150, ""), "F-47: empty root for an intermediate window fails closed; pin the exact end root");
        // F-46: anchor (10, root9) is 141 entries behind the tip (>100),
        // so anchor_tied_to_root rejects it, trusted anchor falls back to
        // genesis, and direct verify of entry 0 fails closed under the
        // bounded-window contract; entry 0 proves via a chained window.
        assert!(!verify_attestation(0, entries[0].1.findings_hash.clone()), "deep verify beyond untied lagging anchor fails closed");
        assert!(chain_window(0, 100, &entries[99].1.entry_hash), "deep entry verifies via bounded window chained to tip");
    }

    #[test]
    fn controller_rotation_guards_last_controller() {
        // F-17: rotation works, removal of the last controller and
        // non-controller rotation are refused.
        let reviewer = sample().reviewer_principal.clone();
        bootstrap_reviewer(&reviewer);
        assert!(!can_remove_controller(1));
        assert!(can_remove_controller(2));
        assert!(set_controller_as(DEPLOYER, DEPLOYER, false).is_err(), "sole controller removal refused");
        assert!(set_controller_as(DEPLOYER, &reviewer, true).is_ok());
        assert!(set_controller_as(&reviewer, DEPLOYER, false).is_ok());
        assert!(set_reviewer_allowed_as(DEPLOYER, &reviewer, true).is_err(), "removed controller loses allowlist power");
        assert!(set_controller_as(DEPLOYER, &reviewer, true).is_err(), "removed controller cannot rotate back");
        assert!(set_controller_as("2vxsx-fae", &reviewer, true).is_err(), "anonymous caller never rotates");
        assert!(set_controller_as(&reviewer, &reviewer, false).is_err(), "last controller removal refused");
        // F-41: management canister can never authenticate as a controller.
        assert!(set_controller_as(&reviewer, "aaaaa-aa", true).is_err(), "management principal cannot be installed as controller");
        assert!(set_controller_as(&reviewer, "aaaaa-aa", false).is_err(), "management principal rejected on removal path too");
        // F-26 (round-3): anonymous-deployer install seeds nobody and
        // is bricked by design — no first-caller claim path exists.
        reset_test_state();
        assert!(derive_init_controllers(&[Principal::anonymous()]).is_err());
        assert!(set_controller_as(DEPLOYER, DEPLOYER, true).is_err(), "empty controller list: no stranger/deployer claim without init seeding");
        assert!(set_controller_as(&reviewer, reviewer.clone(), true).is_err(), "first stranger cannot claim control");
        // Seeded (init deployer) controller can add controllers.
        CONTROLLERS.with(|m| { let _ = m.borrow_mut().insert(DEPLOYER.to_string(), true); });
        assert!(set_controller_as(DEPLOYER, &reviewer, true).is_ok(), "seeded controller can add controllers");
    }
}
