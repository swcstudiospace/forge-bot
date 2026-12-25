// Origin: wanda
//! Forge verdict-attestation canister (Component A, Phase 0 spike).
//!
//! Append-only log with one entry per completed Forge review. Entries form a
//! SHA-256 hash chain; the tip hash is the canister's certified data, and
//! `verify_attestation` is an update call so its answer is consensus-certified.
//!
//! A message that traps rolls back all of its state changes, so the log and
//! its indexes are always consistent with each other.
//!
//! The chain witnesses, it never holds: nothing in Forge blocks on this
//! canister.

use candid::{CandidType, Decode, Encode, Principal};
use ic_stable_structures::memory_manager::{MemoryId, MemoryManager, VirtualMemory};
use ic_stable_structures::storable::{Bound, Storable};
use ic_stable_structures::{DefaultMemoryImpl, StableBTreeMap};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::borrow::Cow;
use std::cell::RefCell;

const MAX_ENTRIES: u64 = 1_000_000;
/// Byte limit of `repo` and `ci_run_id`.
const MAX_TEXT_BYTES: usize = 128;
/// Upper bound of an encoded record; input validation keeps records below it.
const MAX_RECORD_BYTES: u32 = 2_048;
const PAGE_SIZE: usize = 100;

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
    /// Principal that submitted the record.
    pub attested_by: String,
    /// `entry_hash` of the previous entry, "" for entry 0.
    pub prev_hash: String,
    pub entry_hash: String,
}

#[derive(CandidType, Deserialize, Clone, Debug, PartialEq)]
pub enum AttestError {
    CallerMismatch,
    NotAllowlisted,
    InvalidInput(String),
    LogFull,
}

impl Storable for Attestation {
    fn to_bytes(&self) -> Cow<'_, [u8]> {
        Cow::Owned(Encode!(self).expect("encode attestation"))
    }

    fn into_bytes(self) -> Vec<u8> {
        Encode!(&self).expect("encode attestation")
    }

    fn from_bytes(bytes: Cow<'_, [u8]>) -> Self {
        Decode!(&bytes, Attestation).expect("decode attestation")
    }

    const BOUND: Bound = Bound::Bounded {
        max_size: MAX_RECORD_BYTES,
        is_fixed_size: false,
    };
}

type Memory = VirtualMemory<DefaultMemoryImpl>;
type Map<K, V> = RefCell<StableBTreeMap<K, V, Memory>>;

thread_local! {
    static MEMORY: MemoryManager<DefaultMemoryImpl> =
        MemoryManager::init(DefaultMemoryImpl::default());

    static LOG: Map<u64, Attestation> = map(0);
    /// Hash of a normalised input -> log index.
    static DEDUP: Map<[u8; 32], u64> = map(1);
    /// (SHA-256 of repo, pr, log index).
    static BY_PR: Map<([u8; 32], u64, u64), ()> = map(2);
    static ALLOWLIST: Map<Principal, ()> = map(3);
    static CONTROLLERS: Map<Principal, ()> = map(4);
}

fn map<K: Storable + Ord + Clone, V: Storable>(id: u8) -> Map<K, V> {
    MEMORY.with(|m| RefCell::new(StableBTreeMap::init(m.get(MemoryId::new(id)))))
}

// ---- hashing ----

/// SHA-256 update with a length prefix, so field boundaries are unambiguous.
fn update_field(h: &mut Sha256, field: &str) {
    h.update((field.len() as u64).to_be_bytes());
    h.update(field.as_bytes());
}

/// The chain hash of `a`, computed from every field except `entry_hash`.
/// `prev_hash` must be "" or 64 hex chars.
fn entry_hash(a: &Attestation) -> String {
    let mut prev_root = [0u8; 32];
    if !a.prev_hash.is_empty() {
        hex::decode_to_slice(&a.prev_hash, &mut prev_root).expect("prev_hash is a SHA-256 hex");
    }
    let mut h = Sha256::new();
    h.update(prev_root);
    h.update(a.log_index.to_be_bytes());
    for field in [
        a.repo.as_str(),
        &a.pr.to_string(),
        &a.commit_sha,
        &a.reviewer_principal,
        &a.score,
        &a.verdict,
        &a.findings_hash,
        &a.ci_run_id,
        &a.timestamp.to_string(),
        &a.attested_by,
    ] {
        update_field(&mut h, field);
    }
    hex::encode(h.finalize())
}

/// Identity of a submission: every input field. `attested_by` always equals
/// `reviewer_principal`, so it needs no separate part.
fn dedup_key(input: &AttestationInput) -> [u8; 32] {
    let mut h = Sha256::new();
    for field in [
        input.repo.as_str(),
        &input.pr.to_string(),
        &input.commit_sha,
        &input.reviewer_principal,
        &input.score,
        &input.verdict,
        &input.findings_hash,
        &input.ci_run_id,
    ] {
        update_field(&mut h, field);
    }
    h.finalize().into()
}

fn repo_key(repo: &str) -> [u8; 32] {
    Sha256::digest(repo.as_bytes()).into()
}

// ---- validation ----

/// A principal that some user identity can authenticate as.
fn parse_principal(text: &str) -> Result<Principal, String> {
    let p = Principal::from_text(text).map_err(|e| format!("invalid principal: {e}"))?;
    check_principal(p)?;
    Ok(p)
}

fn check_principal(p: Principal) -> Result<(), String> {
    if p == Principal::anonymous() || p == Principal::management_canister() {
        return Err("the anonymous and management principals are not allowed".to_string());
    }
    Ok(())
}

fn check_text(name: &str, value: &str) -> Result<(), String> {
    if value.is_empty() || value.len() > MAX_TEXT_BYTES || value.chars().any(char::is_control) {
        return Err(format!(
            "{name} must be 1..={MAX_TEXT_BYTES} bytes without control characters"
        ));
    }
    Ok(())
}

fn normalize_hex(name: &str, value: &mut str, lens: &[usize]) -> Result<(), String> {
    if !lens.contains(&value.len()) || !value.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(format!("{name} must be a hex string of length {lens:?}"));
    }
    value.make_ascii_lowercase();
    Ok(())
}

/// Validates every field and rewrites hex digests and the principal to their
/// canonical spelling. Returns the reviewer.
fn normalize(input: &mut AttestationInput) -> Result<Principal, String> {
    check_text("repo", &input.repo)?;
    check_text("ci_run_id", &input.ci_run_id)?;
    normalize_hex("commit_sha", &mut input.commit_sha, &[40, 64])?;
    normalize_hex("findings_hash", &mut input.findings_hash, &[64])?;
    if !matches!(input.score.as_bytes(), [b'0'..=b'5', b'/', b'5']) {
        return Err("score must be \"0/5\"..\"5/5\"".to_string());
    }
    if input.verdict != "pass" && input.verdict != "changes-requested" {
        return Err("verdict must be \"pass\" or \"changes-requested\"".to_string());
    }
    let reviewer = parse_principal(&input.reviewer_principal)
        .map_err(|e| format!("reviewer_principal: {e}"))?;
    input.reviewer_principal = reviewer.to_text();
    Ok(reviewer)
}

// ---- state transitions (caller and time are injected for host tests) ----

fn init_controllers(controllers: &[Principal]) -> Result<(), String> {
    if controllers.is_empty() {
        return Err("init needs at least one controller".to_string());
    }
    for &p in controllers {
        check_principal(p)?;
    }
    CONTROLLERS.with_borrow_mut(|c| {
        for &p in controllers {
            c.insert(p, ());
        }
    });
    Ok(())
}

fn require_controller(caller: Principal) -> Result<(), String> {
    if CONTROLLERS.with_borrow(|c| c.contains_key(&caller)) {
        Ok(())
    } else {
        Err("caller is not a controller".to_string())
    }
}

fn set_reviewer_as(caller: Principal, reviewer: &str, allowed: bool) -> Result<(), String> {
    require_controller(caller)?;
    let reviewer = parse_principal(reviewer)?;
    ALLOWLIST.with_borrow_mut(|a| {
        if allowed {
            a.insert(reviewer, ());
        } else {
            a.remove(&reviewer);
        }
    });
    Ok(())
}

fn set_controller_as(caller: Principal, controller: &str, allowed: bool) -> Result<(), String> {
    require_controller(caller)?;
    let controller = parse_principal(controller)?;
    CONTROLLERS.with_borrow_mut(|c| {
        if allowed {
            c.insert(controller, ());
        } else if c.len() == 1 && c.contains_key(&controller) {
            return Err("cannot remove the last controller".to_string());
        } else {
            c.remove(&controller);
        }
        Ok(())
    })
}

/// Appends the attestation, or returns the index of an identical earlier one.
fn attest_as(caller: Principal, now: u64, mut input: AttestationInput) -> Result<u64, AttestError> {
    let reviewer = normalize(&mut input).map_err(AttestError::InvalidInput)?;
    if caller != reviewer {
        return Err(AttestError::CallerMismatch);
    }
    if !ALLOWLIST.with_borrow(|a| a.contains_key(&reviewer)) {
        return Err(AttestError::NotAllowlisted);
    }
    let dedup = dedup_key(&input);
    if let Some(index) = DEDUP.with_borrow(|d| d.get(&dedup)) {
        return Ok(index);
    }
    let log_index = count();
    if log_index >= MAX_ENTRIES {
        return Err(AttestError::LogFull);
    }
    let pr_key = (repo_key(&input.repo), input.pr, log_index);
    let mut a = Attestation {
        log_index,
        repo: input.repo,
        pr: input.pr,
        commit_sha: input.commit_sha,
        attested_by: input.reviewer_principal.clone(),
        reviewer_principal: input.reviewer_principal,
        score: input.score,
        verdict: input.verdict,
        findings_hash: input.findings_hash,
        ci_run_id: input.ci_run_id,
        timestamp: now,
        prev_hash: tip().map_or_else(String::new, |t| t.entry_hash),
        entry_hash: String::new(),
    };
    a.entry_hash = entry_hash(&a);
    LOG.with_borrow_mut(|l| l.insert(log_index, a));
    DEDUP.with_borrow_mut(|d| d.insert(dedup, log_index));
    BY_PR.with_borrow_mut(|p| p.insert(pr_key, ()));
    Ok(log_index)
}

fn tip() -> Option<Attestation> {
    LOG.with_borrow(|l| l.last_key_value()).map(|(_, a)| a)
}

fn tip_root() -> [u8; 32] {
    let mut root = [0u8; 32];
    if let Some(a) = tip() {
        hex::decode_to_slice(a.entry_hash, &mut root).expect("entry_hash is a SHA-256 hex");
    }
    root
}

// ---- canister interface ----

fn certify_tip() {
    ic_cdk::api::certified_data_set(tip_root());
}

/// Whether an update message from `caller` is taken: controllers, and reviewers
/// that may attest.
fn may_send(caller: Principal) -> bool {
    CONTROLLERS.with_borrow(|c| c.contains_key(&caller))
        || ALLOWLIST.with_borrow(|a| a.contains_key(&caller))
}

/// Refuses every other update message before it runs, so that no one else can
/// spend the canister's cycles. Queries stay open to all.
#[ic_cdk::inspect_message]
fn inspect() {
    if may_send(ic_cdk::api::msg_caller()) {
        ic_cdk::api::accept_message();
    }
}

/// The controllers are explicit: at init the caller is not the installer.
#[ic_cdk::init]
fn init(controllers: Vec<Principal>) {
    if let Err(e) = init_controllers(&controllers) {
        ic_cdk::trap(&e);
    }
    // The genesis root is certified from the start, not only after the first attestation.
    certify_tip();
}

/// Upgrades clear certified data.
#[ic_cdk::post_upgrade]
fn post_upgrade() {
    certify_tip();
}

#[ic_cdk::update]
fn attest(input: AttestationInput) -> Result<u64, AttestError> {
    let result = attest_as(ic_cdk::api::msg_caller(), ic_cdk::api::time(), input);
    if result.is_ok() {
        certify_tip();
    }
    result
}

#[ic_cdk::update]
fn set_reviewer_allowed(reviewer: String, allowed: bool) -> Result<(), String> {
    set_reviewer_as(ic_cdk::api::msg_caller(), &reviewer, allowed)
}

#[ic_cdk::update]
fn set_controller(controller: String, allowed: bool) -> Result<(), String> {
    set_controller_as(ic_cdk::api::msg_caller(), &controller, allowed)
}

#[ic_cdk::query]
fn is_reviewer_allowed(reviewer: String) -> bool {
    Principal::from_text(reviewer).is_ok_and(|p| ALLOWLIST.with_borrow(|a| a.contains_key(&p)))
}

#[ic_cdk::query]
fn count() -> u64 {
    LOG.with_borrow(|l| l.len())
}

#[ic_cdk::query]
fn log_root() -> String {
    hex::encode(tip_root())
}

#[ic_cdk::query]
fn get_attestation(log_index: u64) -> Option<Attestation> {
    LOG.with_borrow(|l| l.get(&log_index))
}

/// Up to `PAGE_SIZE` entries for the PR in log order, starting after the log
/// index `after`.
#[ic_cdk::query]
fn find_by_pr(repo: String, pr: u64, after: Option<u64>) -> Vec<Attestation> {
    let Some(start) = after.map_or(Some(0), |i| i.checked_add(1)) else {
        return Vec::new();
    };
    let repo = repo_key(&repo);
    BY_PR.with_borrow(|p| {
        p.range((repo, pr, start)..=(repo, pr, u64::MAX))
            .take(PAGE_SIZE)
            .filter_map(|e| get_attestation(e.key().2))
            .collect()
    })
}

/// An update call, so the answer is consensus-certified: the entry exists,
/// has this findings hash, still hashes to its `entry_hash`, and links to the
/// entry before it.
#[ic_cdk::update]
fn verify_attestation(log_index: u64, findings_hash: String) -> bool {
    let Some(a) = get_attestation(log_index) else {
        return false;
    };
    let linked = match log_index.checked_sub(1) {
        None => a.prev_hash.is_empty(),
        Some(i) => get_attestation(i).is_some_and(|prev| prev.entry_hash == a.prev_hash),
    };
    linked && a.findings_hash.eq_ignore_ascii_case(&findings_hash) && a.entry_hash == entry_hash(&a)
}

ic_cdk::export_candid!();

// The interface, in the wasm itself, so that `icp` types and names arguments and replies.
#[cfg(target_arch = "wasm32")]
#[unsafe(link_section = "icp:public candid:service")]
#[used]
static CANDID_SERVICE: [u8; include_bytes!("../../forge-attestation.did").len()] =
    *include_bytes!("../../forge-attestation.did");

#[cfg(test)]
mod tests;
