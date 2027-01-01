// Origin: wanda
use super::*;

const NOW: u64 = 1_700_000_000_000_000_000;

fn admin() -> Principal {
    Principal::from_slice(&[1; 29])
}

fn reviewer() -> Principal {
    Principal::from_slice(&[2; 29])
}

/// Empty state with one controller and one allowlisted reviewer.
fn setup() {
    LOG.with_borrow_mut(|m| m.clear_new());
    DEDUP.with_borrow_mut(|m| m.clear_new());
    BY_PR.with_borrow_mut(|m| m.clear_new());
    ALLOWLIST.with_borrow_mut(|m| m.clear_new());
    CONTROLLERS.with_borrow_mut(|m| m.clear_new());
    init_controllers(&[admin()]).unwrap();
    set_reviewer_as(admin(), &reviewer().to_text(), true).unwrap();
}

fn input(pr: u64) -> AttestationInput {
    AttestationInput {
        repo: "swcstudiospace/Wanda".to_string(),
        pr,
        commit_sha: "ab".repeat(20),
        reviewer_principal: reviewer().to_text(),
        score: "5/5".to_string(),
        verdict: "pass".to_string(),
        findings_hash: "cd".repeat(32),
        ci_run_id: "run-1".to_string(),
    }
}

fn attest_pr(pr: u64) -> u64 {
    attest_as(reviewer(), NOW, input(pr)).unwrap()
}

#[test]
fn init_rejects_unusable_controller_lists() {
    setup();
    for bad in [
        vec![],
        vec![Principal::anonymous()],
        vec![admin(), Principal::management_canister()],
    ] {
        assert!(init_controllers(&bad).is_err(), "{bad:?}");
    }
}

#[test]
fn admin_calls_are_controller_only_and_keep_one_controller() {
    setup();
    let other = Principal::from_slice(&[3; 29]);
    assert!(set_reviewer_as(reviewer(), &other.to_text(), true).is_err());
    assert!(set_controller_as(other, &other.to_text(), true).is_err());
    assert!(!is_reviewer_allowed(other.to_text()));
    assert!(set_reviewer_as(admin(), "2vxsx-fae", true).is_err());

    assert!(set_controller_as(admin(), &admin().to_text(), false).is_err());
    set_controller_as(admin(), &other.to_text(), true).unwrap();
    set_controller_as(other, &admin().to_text(), false).unwrap();
    assert!(set_reviewer_as(admin(), &other.to_text(), true).is_err());
    assert!(set_controller_as(other, &other.to_text(), false).is_err());
}

#[test]
fn only_an_allowlisted_reviewer_attests_for_itself() {
    setup();
    for caller in [admin(), Principal::anonymous()] {
        assert_eq!(
            attest_as(caller, NOW, input(1)),
            Err(AttestError::CallerMismatch)
        );
    }
    set_reviewer_as(admin(), &reviewer().to_text(), false).unwrap();
    assert_eq!(
        attest_as(reviewer(), NOW, input(1)),
        Err(AttestError::NotAllowlisted)
    );
    assert_eq!(count(), 0);
}

#[test]
fn invalid_fields_are_rejected() {
    setup();
    let bad: [fn(&mut AttestationInput); 10] = [
        |i| i.repo = String::new(),
        |i| i.repo = "r".repeat(MAX_TEXT_BYTES + 1),
        |i| i.ci_run_id = "a\nb".to_string(),
        |i| i.commit_sha = "ab".repeat(19),
        |i| i.commit_sha = "zz".repeat(20),
        |i| i.findings_hash = "cd".repeat(20),
        |i| i.score = "6/5".to_string(),
        |i| i.verdict = "lgtm".to_string(),
        |i| i.reviewer_principal = "nobody".to_string(),
        |i| i.reviewer_principal = "aaaaa-aa".to_string(),
    ];
    for (n, spoil) in bad.iter().enumerate() {
        let mut i = input(1);
        spoil(&mut i);
        assert!(
            matches!(
                attest_as(reviewer(), NOW, i),
                Err(AttestError::InvalidInput(_))
            ),
            "case {n}"
        );
    }
    assert_eq!(count(), 0);
}

#[test]
fn resubmission_in_any_hex_case_returns_the_first_index() {
    setup();
    assert_eq!(attest_pr(1), 0);
    let mut upper = input(1);
    upper.commit_sha.make_ascii_uppercase();
    upper.findings_hash.make_ascii_uppercase();
    assert_eq!(attest_as(reviewer(), NOW + 1, upper), Ok(0));
    assert_eq!(count(), 1);
    assert_eq!(get_attestation(0).unwrap().findings_hash, "cd".repeat(32));

    let mut changed = input(1);
    changed.ci_run_id = "run-2".to_string();
    assert_eq!(attest_as(reviewer(), NOW + 1, changed), Ok(1));
}

#[test]
fn largest_accepted_record_is_stored() {
    setup();
    let mut i = input(u64::MAX);
    i.repo = "r".repeat(MAX_TEXT_BYTES);
    i.ci_run_id = "c".repeat(MAX_TEXT_BYTES);
    i.commit_sha = "a".repeat(64);
    i.verdict = "changes-requested".to_string();
    assert_eq!(attest_as(reviewer(), u64::MAX, i), Ok(0));
    assert_eq!(get_attestation(0).unwrap().repo.len(), MAX_TEXT_BYTES);
}

/// Pins the hash layout: the value was computed independently of this crate.
#[test]
fn chain_hash_layout_is_stable() {
    let a = Attestation {
        log_index: 1,
        repo: "o/r".to_string(),
        pr: 7,
        commit_sha: "a".repeat(40),
        reviewer_principal: "p".to_string(),
        score: "5/5".to_string(),
        verdict: "pass".to_string(),
        findings_hash: "b".repeat(64),
        ci_run_id: "9".to_string(),
        timestamp: 42,
        attested_by: "p".to_string(),
        prev_hash: "11".repeat(32),
        entry_hash: String::new(),
    };
    assert_eq!(
        entry_hash(&a),
        "db8874110f875be56d350536c4f1406257c20ee8175dabc92e280234919ddaa7"
    );
}

#[test]
fn entries_chain_and_the_root_follows_the_tip() {
    setup();
    assert_eq!(log_root(), "0".repeat(64));
    attest_pr(1);
    attest_pr(2);
    let (a, b) = (get_attestation(0).unwrap(), get_attestation(1).unwrap());
    assert_eq!(a.prev_hash, "");
    assert_eq!(b.prev_hash, a.entry_hash);
    assert_eq!(log_root(), b.entry_hash);
}

#[test]
fn verify_detects_wrong_hash_and_tampering() {
    setup();
    for pr in 1..=3 {
        attest_pr(pr);
    }
    let findings = "cd".repeat(32);
    assert!((0..3).all(|i| verify_attestation(i, findings.clone())));
    assert!(verify_attestation(1, findings.to_uppercase()));
    assert!(!verify_attestation(1, "ee".repeat(32)));
    assert!(!verify_attestation(3, findings.clone()));

    let original = get_attestation(1).unwrap();
    let store = |a: Attestation| LOG.with_borrow_mut(|l| l.insert(1, a));

    let mut edited = original.clone();
    edited.score = "0/5".to_string();
    store(edited.clone());
    assert!(!verify_attestation(1, findings.clone()));

    // Self-consistent rewrite: the next entry's link exposes it.
    edited.entry_hash = entry_hash(&edited);
    store(edited);
    assert!(!verify_attestation(2, findings.clone()));

    let mut unlinked = original;
    unlinked.prev_hash = "00".repeat(32);
    unlinked.entry_hash = entry_hash(&unlinked);
    store(unlinked);
    assert!(!verify_attestation(1, findings));
}

#[test]
fn find_by_pr_pages_in_log_order() {
    setup();
    let total = PAGE_SIZE as u64 + 5;
    for n in 0..total {
        let mut i = input(1);
        i.ci_run_id = n.to_string();
        attest_as(reviewer(), NOW, i).unwrap();
        attest_as(reviewer(), NOW, input(2)).unwrap();
    }
    let repo = input(1).repo;
    let indexes = |after| -> Vec<u64> {
        find_by_pr(repo.clone(), 1, after)
            .iter()
            .map(|a| a.log_index)
            .collect()
    };
    let first = indexes(None);
    let rest = indexes(first.last().copied());
    assert_eq!(first.len(), PAGE_SIZE);
    let all: Vec<u64> = first.into_iter().chain(rest).collect();
    // PR 2 occupies index 1 only; every later entry belongs to PR 1.
    let expected: Vec<u64> = std::iter::once(0).chain(2..=total).collect();
    assert_eq!(all, expected);
    assert!(indexes(Some(u64::MAX)).is_empty());
    assert!(find_by_pr("other/repo".to_string(), 1, None).is_empty());
}

#[test]
fn only_controllers_and_allowed_reviewers_send_updates() {
    setup();
    assert!(may_send(admin()));
    assert!(may_send(reviewer()));
    assert!(!may_send(Principal::anonymous()));
    assert!(!may_send(Principal::from_slice(&[3; 29])));
    set_reviewer_as(admin(), &reviewer().to_text(), false).unwrap();
    assert!(!may_send(reviewer()));
}
