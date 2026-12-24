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

use candid::{CandidType, Decode, Encode};
use ic_stable_structures::memory_manager::{MemoryId, MemoryManager, VirtualMemory};
use ic_stable_structures::storable::Bound;
use ic_stable_structures::{DefaultMemoryImpl, StableBTreeMap, StableCell};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::borrow::Cow;
use std::cell::RefCell;

const MAX_RECORD_BYTES: u32 = 8_192;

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
    /// Hash-chain link: entry hash of the previous entry (hex), "" for genesis.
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
        Decode!(bytes.as_ref(), Attestation).expect("attestation candid decode")
    }
    const BOUND: Bound = Bound::Bounded {
        max_size: MAX_RECORD_BYTES,
        is_fixed_size: false,
    };
}

/// Pure hash-chain step: SHA-256 over the previous root and every field of the
/// new entry. Deterministic; unit-tested on the host.
pub fn chain_hash(
    prev_root: &[u8; 32],
    log_index: u64,
    input: &AttestationInput,
    timestamp: u64,
    attested_by: &str,
) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(prev_root);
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
}

fn current_root() -> [u8; 32] {
    ROOT.with(|r| {
        let v = r.borrow().get().clone();
        let mut out = [0u8; 32];
        out.copy_from_slice(&v[..32]);
        out
    })
}

/// Append one attestation. Returns the log index assigned.
/// The caller is recorded as `attested_by`; the reviewer principal is carried
/// in the record itself (Forge's principal, design note §5).
#[ic_cdk::update]
pub fn attest(input: AttestationInput) -> u64 {
    let timestamp = ic_cdk::api::time();
    let attested_by = ic_cdk::caller().to_text();
    let prev_root = current_root();
    let log_index = COUNT.with(|c| *c.borrow().get());
    let entry_hash = chain_hash(&prev_root, log_index, &input, timestamp, &attested_by);
    let record = Attestation::from_input(
        &input,
        log_index,
        timestamp,
        attested_by,
        if log_index == 0 {
            String::new()
        } else {
            hex::encode(prev_root)
        },
        hex::encode(entry_hash),
    );
    LOG.with(|l| l.borrow_mut().insert(log_index, record));
    ROOT.with(|r| {
        let _ = r.borrow_mut().set(entry_hash.to_vec());
    });
    COUNT.with(|c| {
        let _ = c.borrow_mut().set(log_index + 1);
    });
    // Publish the chain root as certified data so certified reads can verify
    // the log's tip without trusting a single replica.
    ic_cdk::api::certified_data_set(entry_hash.to_vec());
    log_index
}

#[ic_cdk::query]
pub fn get_attestation(log_index: u64) -> Option<Attestation> {
    LOG.with(|l| l.borrow().get(&log_index))
}

#[ic_cdk::query]
pub fn find_by_pr(repo: String, pr: u64) -> Vec<Attestation> {
    let n = count();
    (0..n)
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

/// Verification as an update call: the answer is consensus-certified.
/// Recomputes the hash chain from genesis to `log_index` from the stored
/// fields and checks the stored entry hash, the findings hash, and — when
/// `log_index` is the tip — the certified chain root.
#[ic_cdk::update]
pub fn verify_attestation(log_index: u64, expected_findings_hash: String) -> bool {
    let target = match get_attestation(log_index) {
        Some(a) => a,
        None => return false,
    };
    if target.findings_hash != expected_findings_hash {
        return false;
    }
    let mut root = genesis_root();
    for i in 0..=log_index {
        let a = match get_attestation(i) {
            Some(a) => a,
            None => return false,
        };
        let input = AttestationInput {
            repo: a.repo.clone(),
            pr: a.pr,
            commit_sha: a.commit_sha.clone(),
            reviewer_principal: a.reviewer_principal.clone(),
            score: a.score.clone(),
            verdict: a.verdict.clone(),
            findings_hash: a.findings_hash.clone(),
            ci_run_id: a.ci_run_id.clone(),
        };
        root = chain_hash(&root, i, &input, a.timestamp, &a.attested_by);
        if hex::encode(root) != a.entry_hash {
            return false;
        }
    }
    if log_index + 1 == count() && hex::encode(root) != log_root() {
        return false;
    }
    true
}

ic_cdk::export_candid!();

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> AttestationInput {
        AttestationInput {
            repo: "swcstudiospace/Cosmo".to_string(),
            pr: 246,
            commit_sha: "ba29f223".to_string(),
            reviewer_principal: "forge-test-principal".to_string(),
            score: "2/5".to_string(),
            verdict: "changes-requested".to_string(),
            findings_hash: "a".repeat(64),
            ci_run_id: "123456789".to_string(),
        }
    }

    #[test]
    fn chain_is_deterministic() {
        let a = chain_hash(&genesis_root(), 0, &sample(), 1_700_000_000, "caller-x");
        let b = chain_hash(&genesis_root(), 0, &sample(), 1_700_000_000, "caller-x");
        assert_eq!(a, b);
    }

    #[test]
    fn chain_detects_field_tamper() {
        let mut tampered = sample();
        let a = chain_hash(&genesis_root(), 0, &sample(), 1_700_000_000, "caller-x");
        tampered.score = "5/5".to_string();
        let b = chain_hash(&genesis_root(), 0, &tampered, 1_700_000_000, "caller-x");
        assert_ne!(a, b, "changing the score must change the entry hash");
    }

    #[test]
    fn chain_detects_order_tamper() {
        let a = chain_hash(&genesis_root(), 0, &sample(), 1_700_000_000, "caller-x");
        let b = chain_hash(&a, 1, &sample(), 1_700_000_100, "caller-x");
        let c = chain_hash(&genesis_root(), 1, &sample(), 1_700_000_100, "caller-x");
        assert_ne!(b, c, "the same entry at a different chain position must differ");
    }
}
