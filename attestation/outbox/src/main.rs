// Origin: wanda
//! Forge attestation outbox (Component A, runner side).
//!
//! Fire-and-forget by design (forge-icp-design/DESIGN-NOTE.md §3):
//! - `submit` appends a verdict record to the local outbox file and returns
//!   immediately. It touches no network. Forge's review flow can never be
//!   blocked by this tool.
//! - `flush` delivers pending entries to the attestation canister. Failures
//!   leave entries pending for the next flush and are reported, but flush
//!   still exits 0 — a chain outage degrades Forge to today's behaviour
//!   (no attestation yet), never to a halt.
//! - `verify` reads an entry back (query) and runs the canister's
//!   consensus-certified `verify_attestation` update call.
//!
//! Usage:
//!   forge-attestation-outbox submit --data-dir <dir> --file <verdict.json>
//!   forge-attestation-outbox flush  --data-dir <dir> --url <replica-url> \
//!       --canister <canister-id> --identity <identity.pem> [--allow-local-replica]
//!   forge-attestation-outbox verify --url <replica-url> --canister <id> \
//!       --identity <identity.pem> --index <n> --findings-hash <hex> [--allow-local-replica]
//! `submit` never waits indefinitely for the outbox lock: after a short
//! bounded wait it appends to a local spill file that the next `flush`
//! merges under the lock, so Forge is never blocked behind a flush.
//!   forge-attestation-outbox pending --data-dir <dir>

use anyhow::{Context, Result};
use candid::{CandidType, Decode, Encode, Principal};
use ic_agent::identity::Secp256k1Identity;
use ic_agent::Agent;
use serde::{Deserialize, Serialize};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(CandidType, Serialize, Deserialize, Clone, Debug)]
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

/// Mirrors `forge-attestation-canister::validate_input` exactly (same field
/// limits and hex rules), so `submit` rejects verdicts the canister would
/// trap on instead of queueing them as poison entries that fail every
/// flush. Keep in sync with the canister's `validate_input`.
fn check_field(name: &str, value: &str, max: usize) -> Result<(), String> {
    if value.is_empty() || value.len() > max || value.chars().any(|c| c.is_control()) {
        return Err(format!("{name} must be 1..={max} bytes without control chars"));
    }
    Ok(())
}

fn is_hex_of_len(value: &str, lens: &[usize]) -> bool {
    lens.contains(&value.len()) && value.bytes().all(|b| b.is_ascii_hexdigit())
}

fn validate_input(input: &AttestationInput) -> Result<(), String> {
    check_field("repo", &input.repo, 128)?;
    check_field("reviewer_principal", &input.reviewer_principal, 128)?;
    // F-27: mirror the canister — reject the management principal
    // (`aaaaa-aa`), which no user identity can authenticate as.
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

/// Canonicalize hex digests to lowercase before storage, so the stored
/// entry matches the lowercase digest standard tooling produces and
/// `verify_attestation`'s comparison (and the canister dedup key) hit.
fn normalize_input(input: &mut AttestationInput) {
    input.commit_sha.make_ascii_lowercase();
    input.findings_hash.make_ascii_lowercase();
    // F-57: canonical `to_text()` principal form (see canister).
    if let Ok(p) = Principal::from_text(&input.reviewer_principal) {
        input.reviewer_principal = p.to_text();
    }
}

fn canonical_principal(value: &str) -> String {
    Principal::from_text(value)
        .map(|p| p.to_text())
        .unwrap_or_else(|_| value.to_string())
}

#[derive(CandidType, Deserialize, Clone, Debug)]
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
    pub attested_by: String,
    pub prev_hash: String,
    pub entry_hash: String,
}

/// F-45: mirrors the canister's structured `attest` rejection type.
#[derive(CandidType, Deserialize, Clone, Debug, PartialEq)]
pub enum AttestError {
    CallerMismatch,
    InvalidInput(String),
    NotAllowlisted,
    QuotaExceeded,
    GlobalCapExceeded,
    Transient(String),
}

/// F-45/F-68: map a structured canister rejection to a delivery outcome.
/// Transient canister states (delisted, inconclusive reconcile) leave
/// the entry pending — they may clear without any local change, so they
/// must never burn attempts toward quarantine. Quota/global-cap
/// rejections never clear on their own (reviewer counts and the global
/// total are monotonic, with no decrement path), so they are `Counted`
/// like delivery errors: each burns one attempt and quarantines at the
/// cap, recoverable via `reset`, instead of wedging the queue head at
/// attempts=0 forever. Only submission-intrinsic rejections are Permanent.
fn classify_attest_error(e: &AttestError) -> FailureKind {
    match e {
        // F-81: NotAllowlisted (delisted reviewer) is operator-intentional
        // and monotonic until relist — Transient wedged the flush head
        // forever (never quarantines, later verdicts starve). Counted
        // burns attempts and quarantines at cap (reset recovers after
        // relist), like quota. Transient (inconclusive reconcile) stays.
        AttestError::NotAllowlisted => FailureKind::Counted,
        AttestError::Transient(_) => FailureKind::Transient,
        AttestError::QuotaExceeded | AttestError::GlobalCapExceeded => FailureKind::Counted,
        AttestError::InvalidInput(_) | AttestError::CallerMismatch => FailureKind::Permanent,
    }
}

#[derive(Serialize, Deserialize, Clone, Debug)]
struct OutboxEntry {
    seq: u64,
    status: String, // "pending" | "acked" | "quarantined"
    verdict: AttestationInput,
    #[serde(default)]
    log_index: Option<u64>,
    /// F-69: failed delivery attempts; repeatedly-undeliverable entries
    /// are quarantined instead of starving every later entry forever.
    #[serde(default)]
    attempts: u64,
}

/// F-69: delivery attempts after which an entry is quarantined (visible
/// in the outbox, skipped by flush) rather than failing every flush.
const MAX_DELIVERY_ATTEMPTS: u64 = 3;

/// F-89: only permanent failures (a verdict that can never encode) may
/// quarantine an entry immediately. F-30: per-entry poison failures (an
/// undecodable `attest` response, a reviewer/identity mismatch) are
/// `Counted`: each burns one attempt, flush stops to preserve seq
/// order until quarantined, and after `MAX_DELIVERY_ATTEMPTS` the entry is quarantined
/// (recoverable via `reset`) rather than wedging the queue forever.
/// F-52: delivery errors are also `Counted` (see
/// `classify_delivery_error`): each burns one attempt and flush stops
/// to preserve seq order until the cap, then the quarantined entry is
/// skipped so a persistent canister rejection (e.g. never allowlisted)
/// cannot block every later verdict forever.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum FailureKind {
    Transient,
    Permanent,
    Counted,
}

fn classify_delivery_error(_msg: &str) -> FailureKind {
    // F-7: never classify Permanent from an error string. The wrapped
    // ic-agent error is untrusted text (a replica/network error page or
    // a compromised response can contain "attest: reviewer quota
    // exceeded" / "global attestation cap" / "invalid input" anywhere),
    // and substring matching it would permanently quarantine a
    // deliverable verdict. Permanent classification requires a locally
    // verified cause — the only such path is the local encode failure
    // in `flush`, which records Permanent directly.
    // F-52: classifying every delivery error Transient never burns an
    // attempt, so a persistent canister rejection (e.g. "reviewer is
    // not on the allowlist") stalls flush at the head of the queue
    // indefinitely and blocks every later verdict. Counted bounds the
    // harm of untrusted text: each flush burns one attempt (flush stops
    // to preserve seq order meanwhile), and at `MAX_DELIVERY_ATTEMPTS`
    // the entry is quarantined — visible and recoverable via `reset`
    // once the cause is fixed — and skipped so later seqs proceed.
    FailureKind::Counted
}

/// F-8 (round-2): flush preserves seq order for EVERY failure kind —
/// stop after a non-quarantined failure (reviewer mismatch, decode,
/// delivery alike); only a quarantined entry may be skipped over.
fn flush_should_stop(quarantined: bool) -> bool {
    !quarantined
}

/// F-76/F-89: record one failed delivery attempt; returns true iff the
/// entry is now quarantined (skipped by later flushes, no longer
/// blocking). Only permanent failures count toward quarantine.
fn record_delivery_failure(entry: &mut OutboxEntry, kind: FailureKind) -> bool {
    match kind {
        FailureKind::Permanent => {
            entry.attempts = MAX_DELIVERY_ATTEMPTS;
            entry.status = "quarantined".to_string();
            true
        }
        FailureKind::Transient => false,
        FailureKind::Counted => {
            entry.attempts = entry.attempts.saturating_add(1);
            if entry.attempts >= MAX_DELIVERY_ATTEMPTS {
                entry.status = "quarantined".to_string();
                true
            } else {
                false
            }
        }
    }
}

/// F-31: window end without overflowing near `u64::MAX` (a CLI-supplied
/// `--index` can be arbitrarily large; plain `+ 100` panics in debug
/// and wraps to a small end in release, defeating the snapshot check).
fn window_end(start: u64, count: u64) -> u64 {
    start.saturating_add(100).min(count)
}

/// F-89: un-quarantine an entry (the `reset` CLI): back to pending with
/// a clean attempt count so a fixed cause can deliver it. Returns true
/// iff the entry was quarantined.
fn reset_entry(entry: &mut OutboxEntry) -> bool {
    if entry.status == "quarantined" {
        entry.status = "pending".to_string();
        entry.attempts = 0;
        true
    } else {
        false
    }
}

/// F-79: uncertified readback must match every locally-known expected
/// field incl. `attested_by == reviewer_principal` (legacy/controller-
/// forged entries where they differ must not pass local checks).
fn readback_matches_expected(r: &Attestation, exp: &AttestationInput) -> bool {
    r.repo == exp.repo
        && r.pr == exp.pr
        && r.commit_sha.eq_ignore_ascii_case(&exp.commit_sha)
        && canonical_principal(&r.reviewer_principal) == exp.reviewer_principal
        && canonical_principal(&r.attested_by) == canonical_principal(&r.reviewer_principal)
        && r.score == exp.score
        && r.verdict == exp.verdict
        && r.findings_hash.eq_ignore_ascii_case(&exp.findings_hash)
        && r.ci_run_id == exp.ci_run_id
}

/// F-69: true iff `reviewer` is the configured delivery identity
/// (canonical principal comparison, spelling-independent).
fn reviewer_matches_identity(reviewer: &str, identity_principal: &str) -> bool {
    canonical_principal(reviewer) == canonical_principal(identity_principal)
}

fn outbox_path(data_dir: &Path) -> PathBuf {
    data_dir.join("outbox.jsonl")
}

/// F-46: quarantine corrupt lines instead of bricking the whole outbox.
/// F-5: a failed quarantine write is an error, never reported as
/// success — callers must not drop the corrupt lines (the next
/// `write_entries` would overwrite the only copy) until they are
/// preserved here.
fn quarantine(data_dir: &Path, name: &str, lines: &[&str]) -> Result<()> {
    if lines.is_empty() {
        return Ok(());
    }
    let p = data_dir.join(format!("{name}.corrupt.{}", lock_token()));
    write_private_new(&p, lines.join("\n").as_bytes())
        .with_context(|| format!("quarantine {} corrupt line(s) to {}", lines.len(), p.display()))?;
    eprintln!("outbox: quarantined {} corrupt line(s) to {}", lines.len(), p.display());
    Ok(())
}

/// F-59: split raw bytes into lossy lines, so one non-UTF-8 corrupt line
/// (e.g. truncated multi-byte char from a partial append) quarantines
/// alone instead of erroring the whole read before per-line handling.
fn lossy_lines(bytes: &[u8]) -> Vec<String> {
    bytes
        .split(|b| *b == b'\n')
        .map(|l| String::from_utf8_lossy(l).trim_end_matches('\r').to_owned())
        .collect()
}

fn parse_entries_lossy(data_dir: &Path, name: &str, bytes: &[u8]) -> Result<Vec<OutboxEntry>> {
    parse_entries_inner(data_dir, name, bytes, true)
}

/// F-20: `write_quarantine=false` is the read-only path (e.g. `pending`,
/// which holds no lock): corrupt lines are skipped with a warning and
/// never written out, so repeated listings cannot duplicate quarantine
/// files or race a concurrent flush. Locked writers pass `true` so
/// corrupt lines are preserved before the next `write_entries`
/// overwrites them.
fn parse_entries_inner(
    data_dir: &Path,
    name: &str,
    bytes: &[u8],
    write_quarantine: bool,
) -> Result<Vec<OutboxEntry>> {
    let mut out = Vec::new();
    let mut bad: Vec<String> = Vec::new();
    for line in lossy_lines(bytes) {
        if line.trim().is_empty() {
            continue;
        }
        match serde_json::from_str(&line) {
            Ok(e) => out.push(e),
            Err(_) => bad.push(line),
        }
    }
    if write_quarantine {
        let refs: Vec<&str> = bad.iter().map(|s| s.as_str()).collect();
        quarantine(data_dir, name, &refs)?;
    } else if !bad.is_empty() {
        eprintln!(
            "outbox: skipped {} corrupt line(s) in {name} (read-only; not quarantined)",
            bad.len()
        );
    }
    Ok(out)
}

fn read_entries(data_dir: &Path) -> Result<Vec<OutboxEntry>> {
    read_entries_inner(data_dir, true)
}

fn read_entries_readonly(data_dir: &Path) -> Result<Vec<OutboxEntry>> {
    read_entries_inner(data_dir, false)
}

fn read_entries_inner(data_dir: &Path, write_quarantine: bool) -> Result<Vec<OutboxEntry>> {
    let path = outbox_path(data_dir);
    match std::fs::read(&path) {
        Ok(bytes) => parse_entries_inner(data_dir, "outbox.jsonl", &bytes, write_quarantine),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e.into()),
    }
}

/// Advisory lockfile serializing submit/flush read-modify-write cycles
/// across processes. `create_new` is the atomic claim; a lock older than
/// 60s is treated as stale (holder died) and reclaimed. The holder writes
/// an ownership token into the lock file and a heartbeat thread refreshes
/// its mtime every 10s while held (flush holds the lock across network
/// delivery, which can exceed 60s), so a live holder is never reclaimed
/// as stale. On drop the file is removed only if it still carries this
/// holder's token, never a successor's.
struct OutboxLock {
    path: PathBuf,
    token: String,
    file: Arc<std::sync::Mutex<std::fs::File>>,
    stop: Arc<AtomicBool>,
    heartbeat: Option<std::thread::JoinHandle<()>>,
}

impl OutboxLock {
    /// Fencing check: the lock path must still name our held file (same
    /// inode) carrying our token. Fails if the lease was reclaimed while
    /// this holder was suspended, so a stale holder never writes entries.
    fn assert_held(&self) -> Result<()> {
        // F-84: heartbeat-loss signal (stop set by heartbeat on lease loss).
        if self.stop.load(Ordering::SeqCst) {
            anyhow::bail!("outbox lock {} lost (heartbeat lease loss)", self.path.display());
        }
        use std::os::unix::fs::MetadataExt;
        // F-22: pin the path's dev/ino before reading its content and
        // re-check after, so a successor's rename+hardlink swap landing
        // between the content read and the inode check cannot pair a
        // stale token read with a fresh inode (or vice versa). This
        // fence runs on every write (write_entries), so a lease lost
        // during a long network delivery fails the ack persist and the
        // entry is safely redelivered via canister dedup.
        let before = std::fs::metadata(&self.path)
            .with_context(|| format!("outbox lock {} lost", self.path.display()))?;
        // F-49: read the token through an O_NOFOLLOW fd and pin its
        // inode, instead of a pathname read that can pair a successor's
        // content with a stale inode view.
        let content = {
            use std::io::Read as _;
            use std::os::unix::fs::OpenOptionsExt as _;
            let mut f = std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&self.path)
                .with_context(|| format!("outbox lock {} lost", self.path.display()))?;
            let fm = f.metadata()?;
            if (before.dev(), before.ino()) != (fm.dev(), fm.ino()) {
                anyhow::bail!("outbox lock {} lost to another holder", self.path.display());
            }
            let mut s = String::new();
            f.read_to_string(&mut s)
                .with_context(|| format!("outbox lock {} lost", self.path.display()))?;
            s
        };
        let path_meta = std::fs::metadata(&self.path)?;
        if (before.dev(), before.ino()) != (path_meta.dev(), path_meta.ino()) {
            anyhow::bail!("outbox lock {} lost to another holder", self.path.display());
        }
        if content.trim() != self.token {
            anyhow::bail!("outbox lock {} lost to another holder", self.path.display());
        }
        let own_meta = self.file.lock().unwrap().metadata()?;
        if (path_meta.dev(), path_meta.ino()) != (own_meta.dev(), own_meta.ino()) {
            anyhow::bail!("outbox lock {} lost to another holder", self.path.display());
        }
        Ok(())
    }
}

impl Drop for OutboxLock {
    fn drop(&mut self) {
        use std::os::unix::fs::MetadataExt;
        self.stop.store(true, Ordering::SeqCst);
        if let Some(h) = self.heartbeat.take() {
            let _ = h.join();
        }
        // F-17/F-49: if the path no longer names our inode/token (via
        // inode-pinned O_NOFOLLOW fd read), it belongs to a successor —
        // never rename it away or strand it in trash.
        let ours_now = {
            let own = self.file.lock().unwrap().metadata();
            own.map(|o| lock_path_carries(&self.path, &self.token, o.dev(), o.ino()))
                .unwrap_or(false)
        };
        if !ours_now {
            return;
        }
        // Atomically claim the path by rename, verify token+inode on the
        // claimed file, and only then unlink it; a successor's lock is
        // restored by hard-link (which never overwrites an existing path).
        let trash = self
            .path
            .with_file_name(format!("outbox.lock.drop.{}", lock_token()));
        if std::fs::rename(&self.path, &trash).is_ok() {
            let ours = std::fs::read_to_string(&trash)
                .map(|c| c.trim() == self.token)
                .unwrap_or(false)
                && std::fs::metadata(&trash)
                    .map(|m| {
                        let own = self.file.lock().unwrap().metadata();
                        own.map(|o| (m.dev(), m.ino()) == (o.dev(), o.ino()))
                            .unwrap_or(false)
                    })
                    .unwrap_or(false);
            if !ours {
                // F-44/F-45: only unlink trash when the restore hard-link
                // succeeded (path absent). If hard_link failed because a
                // successor now owns <path>, trash is that successor's sole
                // link — leave it (its assert_held will fence it out) rather
                // than deleting the successor's lock file.
                if std::fs::hard_link(&trash, &self.path).is_ok() {
                    let _ = std::fs::remove_file(&trash);
                }
            } else {
                let _ = std::fs::remove_file(&trash);
            }
        }
    }
}

/// F-49: true iff `path`, opened `O_NOFOLLOW` and read through that fd,
/// still names inode `(dev, ino)` carrying `token`. Pins content and
/// inode to one open file description instead of pairing a pathname
/// content read with a separate pathname metadata read.
fn lock_path_carries(path: &Path, token: &str, dev: u64, ino: u64) -> bool {
    use std::io::Read as _;
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    let mut f = match std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
    {
        Ok(f) => f,
        Err(_) => return false,
    };
    let m = match f.metadata() {
        Ok(m) => m,
        Err(_) => return false,
    };
    if (m.dev(), m.ino()) != (dev, ino) {
        return false;
    }
    let mut s = String::new();
    f.read_to_string(&mut s)
        .map(|_| s.trim() == token)
        .unwrap_or(false)
}

fn lock_token() -> String {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    // F-21: suffix from /dev/urandom so tokens (lock ownership, tmp and
    // claim filenames) are not predictable from pid+nanos+counter.
    let mut rnd = [0u8; 8];
    // F-26: fail closed — a predictable token (pid-nanos-counter only)
    // would make lock/tmp/claim names pre-plantable in a shared data_dir.
    let rand_hex = {
        use std::io::Read;
        // F-15: never panic here — lock_token is reachable from Drop
        // (OutboxLock/SpillLock trash names), where a panic during
        // unwinding aborts. Fall back to a splitmix64 mix of
        // pid/nanos/counter (still unique per call via the counter).
        match std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut rnd)) {
            Ok(()) => rnd.iter().map(|b| format!("{b:02x}")).collect::<String>(),
            Err(_) => {
                let mut z = (nanos as u64)
                    ^ (std::process::id() as u64).wrapping_mul(0x9E37_79B9_7F4A_7C15)
                    ^ COUNTER.load(Ordering::SeqCst).wrapping_mul(0xBF58_476D_1CE4_E5B9);
                z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
                z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
                format!("{:016x}", z ^ (z >> 31))
            }
        }
    };
    format!(
        "{}-{nanos}-{}-{rand_hex}",
        std::process::id(),
        COUNTER.fetch_add(1, Ordering::SeqCst)
    )
}

/// F-21: restrict a just-opened file to owner-only access.
fn make_private(f: &std::fs::File) {
    use std::os::unix::fs::PermissionsExt;
    let _ = f.set_permissions(std::fs::Permissions::from_mode(0o600));
}

/// F-60: create a new private file O_EXCL|O_NOFOLLOW, so a pre-planted
/// symlink/file at a predictable tmp path fails closed instead of being
/// followed/truncated/chmodded through `make_private`.
fn create_private_new_nofollow(path: &Path) -> Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt;
    Ok(std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(path)?)
}

/// F-21: create-new private write (0600) for quarantine copies.
fn write_private_new(path: &Path, bytes: &[u8]) -> Result<()> {
    let mut f = create_private_new_nofollow(path)?;
    f.write_all(bytes)?;
    f.sync_all()?;
    Ok(())
}

/// Refresh the lock file's mtime every 10s until `stop` is set, but only
/// while the file still carries `token` (a reclaimed lock belongs to its
/// new holder and must not be touched again).
fn spawn_heartbeat(
    file: Arc<std::sync::Mutex<std::fs::File>>,
    path: PathBuf,
    token: String,
    stop: Arc<AtomicBool>,
) -> std::thread::JoinHandle<()> {
    // Refresh via the held FD only (never reopen by path): if the path was
    // reclaimed, writes go to the orphaned inode and touch no successor.
    std::thread::spawn(move || {
        use std::io::Seek;
        use std::os::unix::fs::MetadataExt;
        while !stop.load(Ordering::SeqCst) {
            for _ in 0..100 {
                if stop.load(Ordering::SeqCst) {
                    return;
                }
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
            // F-7 (round-2): check + write under ONE lock hold, so the
            // lease cannot be reclaimed between check and write.
            let ours = {
                let mut f = file.lock().unwrap();
                // F-49: verify via an inode-pinned O_NOFOLLOW fd read
                // (as in assert_held), never pathname read+metadata.
                let checked = match f.metadata() {
                    Ok(own) => {
                        use std::io::Read as _;
                        use std::os::unix::fs::OpenOptionsExt as _;
                        let opened = std::fs::OpenOptions::new()
                            .read(true)
                            .custom_flags(libc::O_NOFOLLOW)
                            .open(&path)
                            .and_then(|mut pf| {
                                let pm = pf.metadata()?;
                                let mut c = String::new();
                                pf.read_to_string(&mut c)?;
                                Ok((pm, c))
                            });
                        match opened {
                            Ok((pm, c)) => {
                                c.trim() == token
                                    && (pm.dev(), pm.ino()) == (own.dev(), own.ino())
                            }
                            Err(_) => false,
                        }
                    }
                    Err(_) => false,
                };
                if checked {
                    let _ = f.seek(std::io::SeekFrom::Start(0));
                    let _ = f.write_all(token.as_bytes());
                    let _ = f.set_len(token.len() as u64); // F-43: no trailing bytes
                }
                checked
            };
            if !ours {
                // F-84: signal lease loss to the main thread (stop flag)
                // instead of exiting silently — flush must not keep
                // delivering for 120s/entry believing it holds the lock.
                stop.store(true, Ordering::SeqCst);
                return;
            }
        }
    })
}

fn acquire_lock(data_dir: &Path) -> Result<OutboxLock> {
    // F-35 (round-3): bounded wait (120s), never indefinite. A live-but-
    // wedged holder refreshes its heartbeat while its main thread is stuck
    // in a network call, so the 60s stale rule may never fire; queueing
    // forever behind it starves flush and grows spill unbounded. Callers
    // fail closed (submit spills locally; flush reports and exits 0 path
    // is via its own handling) instead of deadlocking.
    match acquire_lock_deadline(data_dir, Some(std::time::Instant::now() + std::time::Duration::from_secs(120)))? {
        Some(l) => Ok(l),
        None => anyhow::bail!("outbox lock busy after 120s (live holder wedged?); refusing to block indefinitely"),
    }
}

/// Bounded lock acquisition for `submit`, which must return immediately and
/// never block Forge: a live flush holder refreshes the lock via heartbeat,
/// so the 60s stale rule may never fire behind a stuck network call.
/// Returns `Ok(None)` when the deadline passes; the caller queues locally
/// (spill file) instead of waiting.
fn acquire_lock_with_timeout(
    data_dir: &Path,
    timeout: std::time::Duration,
) -> Result<Option<OutboxLock>> {
    acquire_lock_deadline(
        data_dir,
        Some(std::time::Instant::now() + timeout),
    )
}

fn acquire_lock_deadline(
    data_dir: &Path,
    deadline: Option<std::time::Instant>,
) -> Result<Option<OutboxLock>> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    std::fs::create_dir_all(data_dir)?;
    let path = data_dir.join("outbox.lock");
    loop {
        if let Some(d) = deadline {
            if std::time::Instant::now() >= d {
                return Ok(None);
            }
        }
        match std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path) {
            Ok(f) => {
                make_private(&f);
                let token = lock_token();
                let file = Arc::new(std::sync::Mutex::new(f));
                file.lock().unwrap().write_all(token.as_bytes())?;
                let stop = Arc::new(AtomicBool::new(false));
                let heartbeat =
                    spawn_heartbeat(file.clone(), path.clone(), token.clone(), stop.clone());
                return Ok(Some(OutboxLock {
                    path,
                    token,
                    file,
                    stop,
                    heartbeat: Some(heartbeat),
                }));
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                let observed = std::fs::read_to_string(&path).ok();
                let observed_meta = std::fs::metadata(&path).ok();
                let stale = observed_meta
                    .as_ref()
                    .and_then(|m| m.modified().ok())
                    .and_then(|t| t.elapsed().ok())
                    .map(|d| d.as_secs() > 60)
                    .unwrap_or(false);
                if stale {
                    if let (Some(content), Some(meta)) = (observed, observed_meta) {
                        let tok = content.trim().to_string();
                        // Atomically claim the old inode by rename (only one
                        // contender wins), then recheck token+inode+staleness
                        // on the claimed file before unlinking it. A refreshed
                        // or successor lock is restored via hard-link, which
                        // never overwrites an existing path.
                        let stale_path =
                            path.with_file_name(format!("outbox.lock.stale.{}", lock_token()));
                        if std::fs::rename(&path, &stale_path).is_ok() {
                            let same = std::fs::read_to_string(&stale_path)
                                .map(|c| c.trim() == tok)
                                .unwrap_or(false)
                                && std::fs::metadata(&stale_path)
                                    .map(|m| {
                                        (m.dev(), m.ino()) == (meta.dev(), meta.ino())
                                            && m.modified()
                                                .ok()
                                                .and_then(|t| t.elapsed().ok())
                                                .map(|d| d.as_secs() > 60)
                                                .unwrap_or(false)
                                    })
                                    .unwrap_or(false);
                            if same {
                                let _ = std::fs::remove_file(&stale_path);
                            } else if std::fs::hard_link(&stale_path, &path).is_ok() {
                                let _ = std::fs::remove_file(&stale_path);
                            } // else F-44: leave successor inode linked via stale_path; never delete it.
                            continue;
                        }
                    }
                }
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
            Err(e) => return Err(e.into()),
        }
    }
}

/// F-88: kernel-held `flock` on a persistent (never renamed/unlinked)
/// file, held across the `outbox.jsonl` rename itself. Unlike the
/// mtime/token lock, `flock` on this stable inode serializes writers
/// even after a lease reclaim, so a resumed stale holder cannot rename
/// its snapshot over a successor's file: it must first take the fence,
/// re-assert its lease, and only then rename.
struct WriteFence {
    file: std::fs::File,
}

impl WriteFence {
    fn acquire(data_dir: &Path) -> Result<Self> {
        // F-7 (round-2): short bounded wait. The fence is held only
        // across tmp-write+rename (never network), so 120s let a busy
        // fence defeat submit's 2s bounded-lock promise and hang
        // flush per-ack; 2s matches submit's budget and fails closed.
        Self::acquire_with_timeout(data_dir, std::time::Duration::from_secs(2))
    }

    fn acquire_with_timeout(data_dir: &Path, timeout: std::time::Duration) -> Result<Self> {
        use std::os::unix::io::AsRawFd;
        std::fs::create_dir_all(data_dir)?;
        let file = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .open(data_dir.join("outbox.write.lock"))?;
        let deadline = std::time::Instant::now() + timeout;
        loop {
            let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
            if rc == 0 {
                return Ok(WriteFence { file });
            }
            if std::time::Instant::now() >= deadline {
                anyhow::bail!("outbox write fence busy");
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
    }
}

impl Drop for WriteFence {
    fn drop(&mut self) {
        use std::os::unix::io::AsRawFd;
        unsafe {
            libc::flock(self.file.as_raw_fd(), libc::LOCK_UN);
        }
    }
}

fn write_entries(data_dir: &Path, entries: &[OutboxEntry], lock: &OutboxLock) -> Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    std::fs::create_dir_all(data_dir)?;
    // F-17/F-19/F-88: take the persistent-inode flock BEFORE any
    // assert_held and hold it across assert+tmp-write+rename, so no
    // check-then-rename window exists for a suspended stale holder to
    // overwrite a successor's snapshot (and no tmp leaks on bail).
    let _fence = WriteFence::acquire(data_dir)?;
    lock.assert_held()?;
    let tmp = data_dir.join(format!("outbox.jsonl.tmp.{}", lock_token()));
    let result = (|| -> Result<()> {
        lock.assert_held()?;
        let mut text = String::new();
        for e in entries {
            text.push_str(&serde_json::to_string(e)?);
            text.push('\n');
        }
        {
            // F-60: O_EXCL|O_NOFOLLOW via helper — even if the
            // lock_token fallback made `tmp` predictable, a planted
            // symlink now errors instead of being followed.
            let mut f = create_private_new_nofollow(&tmp)?;
            make_private(&f);
            f.write_all(text.as_bytes())?;
            f.sync_all()?;
        }
        lock.assert_held()?;
        std::fs::rename(&tmp, outbox_path(data_dir))?;
        std::fs::File::open(data_dir)?.sync_all()?;
        Ok(())
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result
}

/// Append-only spill file `submit` writes to when the outbox lock is held
/// by a flush past submit's bounded wait. `flush` merges it under the lock;
/// writing it never requires the lock, so submit cannot hang behind flush
/// (whose in-memory snapshot would otherwise overwrite a lock-free append
/// to `outbox.jsonl`).
fn spill_path(data_dir: &Path) -> PathBuf {
    data_dir.join("outbox-spill.jsonl")
}

fn read_spill_entries_readonly(data_dir: &Path) -> Result<Vec<OutboxEntry>> {
    read_spill_entries_inner(data_dir, false)
}

fn read_spill_entries_inner(
    data_dir: &Path,
    write_quarantine: bool,
) -> Result<Vec<OutboxEntry>> {
    match std::fs::read(spill_path(data_dir)) {
        Ok(bytes) => {
            parse_entries_inner(data_dir, "outbox-spill.jsonl", &bytes, write_quarantine)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e.into()),
    }
}

/// F-60: short lock serializing spill appends against flush's
/// rename-claim+read. Without it a writer holding a pre-rename FD could
/// write to the claimed inode after flush read it, losing the entry on
/// unlink while reporting queued. Held only for open/write (writer) or
/// rename/read (merger) — never across network or `write_entries`.
/// Lock order is always outbox lock -> spill lock.
struct SpillLock {
    path: PathBuf,
    token: String,
    file: Arc<std::sync::Mutex<std::fs::File>>,
    stop: Arc<AtomicBool>,
    heartbeat: Option<std::thread::JoinHandle<()>>,
}

impl SpillLock {
    /// F-80 fencing: path must still name our inode carrying our token.
    fn assert_held(&self) -> Result<()> {
        if self.stop.load(Ordering::SeqCst) {
            anyhow::bail!("spill lock {} lost (heartbeat lease loss)", self.path.display());
        }
        use std::os::unix::fs::MetadataExt;
        // F-49: token read through an O_NOFOLLOW fd pinned by inode.
        let content = {
            use std::io::Read as _;
            use std::os::unix::fs::OpenOptionsExt as _;
            let mut f = std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&self.path)
                .with_context(|| format!("spill lock {} lost", self.path.display()))?;
            let mut s = String::new();
            f.read_to_string(&mut s)
                .with_context(|| format!("spill lock {} lost", self.path.display()))?;
            s
        };
        if content.trim() != self.token {
            anyhow::bail!("spill lock {} lost to another holder", self.path.display());
        }
        let pm = std::fs::metadata(&self.path)?;
        let om = self.file.lock().unwrap().metadata()?;
        if (pm.dev(), pm.ino()) != (om.dev(), om.ino()) {
            anyhow::bail!("spill lock {} lost to another holder", self.path.display());
        }
        Ok(())
    }
}

impl Drop for SpillLock {
    fn drop(&mut self) {
        use std::os::unix::fs::MetadataExt;
        self.stop.store(true, Ordering::SeqCst);
        if let Some(h) = self.heartbeat.take() {
            let _ = h.join();
        }
        // F-17/F-49: successor's lock at the path (checked via
        // inode-pinned O_NOFOLLOW fd read) is never renamed away.
        let ours_now = {
            let own = self.file.lock().unwrap().metadata();
            own.map(|o| lock_path_carries(&self.path, &self.token, o.dev(), o.ino()))
                .unwrap_or(false)
        };
        if !ours_now {
            return;
        }
        // F-80: atomic rename-claim + token+inode verify; restore via
        // hard-link (never overwrite) a successor's lock.
        let trash = self
            .path
            .with_file_name(format!("outbox-spill.lock.drop.{}", lock_token()));
        if std::fs::rename(&self.path, &trash).is_ok() {
            let ours = std::fs::read_to_string(&trash)
                .map(|c| c.trim() == self.token)
                .unwrap_or(false)
                && std::fs::metadata(&trash)
                    .map(|m| {
                        let own = self.file.lock().unwrap().metadata();
                        own.map(|o| (m.dev(), m.ino()) == (o.dev(), o.ino()))
                            .unwrap_or(false)
                    })
                    .unwrap_or(false);
            if !ours {
                if std::fs::hard_link(&trash, &self.path).is_ok() {
                    let _ = std::fs::remove_file(&trash);
                }
            } else {
                let _ = std::fs::remove_file(&trash);
            }
        }
    }
}

fn acquire_spill_lock(data_dir: &Path) -> Result<SpillLock> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    std::fs::create_dir_all(data_dir)?;
    let path = data_dir.join("outbox-spill.lock");
    // Deadline bounds the wait; heartbeat (below) keeps a live holder's
    // mtime fresh so the >60s stale rule never reclaims it (F-80).
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(5);
    loop {
        match std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path) {
            Ok(f) => {
                make_private(&f);
                let token = lock_token();
                let file = Arc::new(std::sync::Mutex::new(f));
                file.lock().unwrap().write_all(token.as_bytes())?;
                let stop = Arc::new(AtomicBool::new(false));
                let heartbeat =
                    spawn_heartbeat(file.clone(), path.clone(), token.clone(), stop.clone());
                return Ok(SpillLock {
                    path,
                    token,
                    file,
                    stop,
                    heartbeat: Some(heartbeat),
                });
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                let observed = std::fs::read_to_string(&path).ok();
                let observed_meta = std::fs::metadata(&path).ok();
                let stale = observed_meta
                    .as_ref()
                    .and_then(|m| m.modified().ok())
                    .and_then(|t| t.elapsed().ok())
                    .map(|d| d.as_secs() > 60)
                    .unwrap_or(false);
                if stale {
                    if let (Some(content), Some(meta)) = (observed, observed_meta) {
                        let tok = content.trim().to_string();
                        // F-80: rename-claim + token+inode+staleness recheck
                        // before unlink; restore successor via hard-link.
                        let stale_path =
                            path.with_file_name(format!("outbox-spill.lock.stale.{}", lock_token()));
                        if std::fs::rename(&path, &stale_path).is_ok() {
                            let same = std::fs::read_to_string(&stale_path)
                                .map(|c| c.trim() == tok)
                                .unwrap_or(false)
                                && std::fs::metadata(&stale_path)
                                    .map(|m| {
                                        (m.dev(), m.ino()) == (meta.dev(), meta.ino())
                                            && m.modified()
                                                .ok()
                                                .and_then(|t| t.elapsed().ok())
                                                .map(|d| d.as_secs() > 60)
                                                .unwrap_or(false)
                                    })
                                    .unwrap_or(false);
                            if same {
                                let _ = std::fs::remove_file(&stale_path);
                            } else if std::fs::hard_link(&stale_path, &path).is_ok() {
                                let _ = std::fs::remove_file(&stale_path);
                            }
                            continue;
                        }
                    }
                }
                if std::time::Instant::now() >= deadline {
                    anyhow::bail!("outbox spill lock busy");
                }
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
            Err(e) => return Err(e.into()),
        }
    }
}

/// Terminate a partial final line (torn append: no trailing newline)
/// so the next append cannot splice two entries into one corrupt line.
fn terminate_partial_final_line(f: &mut std::fs::File) -> Result<()> {
    use std::io::{Read, Seek, SeekFrom};
    let len = f.metadata()?.len();
    if len > 0 {
        f.seek(SeekFrom::Start(len - 1))?;
        let mut last = [0u8; 1];
        f.read_exact(&mut last)?;
        if last[0] != b'\n' {
            f.write_all(b"\n")?;
        }
    }
    Ok(())
}

/// F-9 (round-2): fsync the parent directory so a newly created
/// spill/shard directory entry itself survives power loss (as
/// `write_entries`/`restore_claim_locked` already do after rename).
fn sync_data_dir(data_dir: &Path) -> Result<()> {
    std::fs::File::open(data_dir)?.sync_all()?;
    Ok(())
}

fn append_spill_entry(data_dir: &Path, entry: &OutboxEntry) -> Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    // Serialize before opening, then hold the spill lock across
    // open+write so a concurrent rename-claim cannot strand this FD (F-60).
    let line = format!("{}\n", serde_json::to_string(entry)?);
    match acquire_spill_lock(data_dir) {
        Ok(_lock) => {
            _lock.assert_held()?;
            let created = !spill_path(data_dir).exists();
            // F-28: O_NOFOLLOW — a pre-planted spill symlink must fail
            // closed (ELOOP) instead of redirecting the append and the
            // chmod 0600 (`make_private`) to its target outside data_dir,
            // consistent with O_NOFOLLOW identity handling elsewhere.
            let mut f = std::fs::OpenOptions::new()
                .read(true)
                .create(true)
                .append(true)
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
                .open(spill_path(data_dir))?;
            make_private(&f);
            terminate_partial_final_line(&mut f)?;
            f.write_all(line.as_bytes())?;
            f.sync_all()?;
            if created {
                sync_data_dir(data_dir)?;
            }
            // F-26: re-assert after the write (as `write_entries` does): if the
            // process was suspended past the stale lease and the lock/spill was
            // reclaimed+merged, this append landed on a claimed inode and must
            // fail rather than report queued.
            _lock.assert_held()?;
            Ok(())
        }
        Err(lock_err) => {
            // F-34: fire-and-forget must never fail behind a contended
            // spill lock (e.g. a holder suspended near the stale
            // threshold). Fall back to a unique claim shard no lock is
            // needed for; the next flush/submit sweep folds
            // `outbox-spill.claim.*` files in like orphan claims.
            let token = lock_token();
            let staging = data_dir.join(format!("outbox-spill.staging.{token}"));
            let shard = data_dir.join(format!("outbox-spill.claim.{token}"));
            let fallback = (|| -> Result<()> {
                std::fs::create_dir_all(data_dir)?;
                // F-51: write a staging file the sweep never matches,
                // sync it, then rename atomically into claim.* — a
                // concurrent sweep can only see complete shards, never
                // a partially-written one it would quarantine/unlink.
                let mut f = std::fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .open(&staging)?;
                make_private(&f);
                f.write_all(line.as_bytes())?;
                f.sync_all()?;
                drop(f);
                std::fs::rename(&staging, &shard)?;
                sync_data_dir(data_dir)?;
                Ok(())
            })();
            fallback.with_context(|| {
                format!("spill lock unavailable ({lock_err:#}) and fallback shard write failed")
            })
        }
    }
}

/// Restore a claimed spill file to the spill path. Caller must hold the
/// spill lock. If a new spill file already exists, append the claim's
/// bytes to it instead of losing the claimed entries.
fn restore_claim_locked(claim: &Path, spill: &Path) -> Result<()> {
    // F-22: rename (single name, no hard-link window where claim and
    // spill alias one inode) when no spill exists yet; caller holds
    // the spill lock. The copy-prepend path below handles existing spill.
    if !spill.exists() && std::fs::rename(claim, spill).is_ok() {
        if let Ok(f) = std::fs::File::open(spill) {
            make_private(&f);
        }
        if let Some(dir) = spill.parent() {
            if let Ok(d) = std::fs::File::open(dir) {
                let _ = d.sync_all();
            }
        }
        return Ok(());
    }
    let bytes = std::fs::read(claim)?;
    // F-52: claim entries are older than entries appended to a new
    // spill after the claim rename. Prepend (rewrite claim+existing)
    // instead of appending, preserving file/seq order at next merge.
    // Never discard pre-existing spill entries on a read failure:
    // propagate like the claim read above (only an absent spill is empty).
    let existing = match std::fs::read(spill) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
        Err(e) => return Err(e.into()),
    };
    // F-46: write to a tmp file in the same directory and rename it over
    // the spill path (under the spill lock) — never truncate-rewrite the
    // spill in place. A crash/disk-full part-way through the concatenated
    // write would otherwise destroy the pre-existing spill entries, whose
    // only copy was that file. The claim is removed only after the rename
    // lands, so a failed restore leaves both copies intact.
    let tmp = spill.with_file_name(format!("outbox-spill.restore.{}", lock_token()));
    let written = (|| -> Result<()> {
        use std::os::unix::fs::OpenOptionsExt;
        // F-41 (round-4): restored spill must be 0600 like every other
        // outbox file, not umask-default (commonly 0644) until a later
        // append happens to chmod it.
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)?;
        make_private(&f);
        f.write_all(&bytes)?;
        if !bytes.is_empty() && !bytes.ends_with(b"\n") {
            f.write_all(b"\n")?;
        }
        if !existing.is_empty() {
            f.write_all(&existing)?;
        }
        if !existing.is_empty() && !existing.ends_with(b"\n") {
            f.write_all(b"\n")?;
        }
        // F-20: both segment boundaries are terminated above; no second
        // newline check on `bytes` — it would splice a blank line here.
        f.sync_all()?;
        drop(f);
        std::fs::rename(&tmp, spill)?;
        if let Some(dir) = spill.parent() {
            std::fs::File::open(dir)?.sync_all()?;
        }
        Ok(())
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&tmp);
        return written;
    }
    let _ = std::fs::remove_file(claim);
    Ok(())
}

fn restore_claim(data_dir: &Path, claim: &Path) -> Result<()> {
    let _lock = acquire_spill_lock(data_dir)?;
    restore_claim_locked(claim, &spill_path(data_dir))
}

/// F-87: orphan spill claims left by a crash/power loss between the
/// rename-claim in `merge_spill` and the claim unlink.
/// F-48: order by creation time — the token's embedded nanosecond
/// timestamp (`lock_token()` is `{pid}-{nanos}-{counter}`), falling back
/// to file mtime for tokens without one — NOT lexicographically, which
/// sorts primarily by pid (and unpadded counter) and would fold shards
/// from different submitter processes in the wrong submission order.
/// F-8 (round-2): a crash between the fallback staging sync and its
/// rename strands the only copy in `outbox-spill.staging.*`, so recovery
/// must recognize staging files alongside claims. A staging file is
/// complete (safe to fold) only once newline-terminated; an
/// empty/unterminated one is an in-flight write and is left alone.
fn is_staging_file(p: &Path) -> bool {
    p.file_name()
        .and_then(|n| n.to_str())
        .map(|n| n.starts_with("outbox-spill.staging."))
        .unwrap_or(false)
}

fn staging_complete(p: &Path) -> bool {
    std::fs::read(p)
        .map(|b| !b.is_empty() && b.ends_with(b"\n"))
        .unwrap_or(false)
}

fn orphan_claim_files(data_dir: &Path) -> Vec<PathBuf> {
    fn claim_order_key(p: &Path) -> (u128, u64, std::ffi::OsString) {
        let name = p.file_name().map(|n| n.to_os_string()).unwrap_or_default();
        let token = p
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| {
                n.strip_prefix("outbox-spill.claim.")
                    .or_else(|| n.strip_prefix("outbox-spill.staging."))
            })
            .unwrap_or("");
        let mut parts = token.split('-');
        let nanos: Option<u128> = match (parts.next(), parts.next()) {
            (Some(_pid), Some(n)) => n.parse().ok(),
            _ => None,
        };
        // F-52: token is `pid-nanos-counter-randhex`; the counter is
        // the third field, not the last (which is the random suffix).
        let counter: u64 = token
            .split('-')
            .nth(2)
            .and_then(|c| c.parse().ok())
            .unwrap_or(0);
        let created = nanos.unwrap_or_else(|| {
            std::fs::metadata(p)
                .and_then(|m| m.modified())
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        });
        (created, counter, name)
    }
    let mut files: Vec<PathBuf> = match std::fs::read_dir(data_dir) {
        Ok(rd) => rd
            .filter_map(|e| e.ok())
            .map(|e| e.path())
            .filter(|p| {
                p.file_name()
                    .and_then(|n| n.to_str())
                    .map(|n| {
                        n.starts_with("outbox-spill.claim.")
                            || n.starts_with("outbox-spill.staging.")
                    })
                    .unwrap_or(false)
            })
            .collect(),
        Err(_) => Vec::new(),
    };
    files.sort_by_key(|p| claim_order_key(p));
    files
}

fn read_claim_entries(
    data_dir: &Path,
    claim: &Path,
    write_quarantine: bool,
) -> Result<Vec<OutboxEntry>> {
    match std::fs::read(claim) {
        Ok(bytes) => {
            parse_entries_inner(data_dir, "outbox-spill.jsonl", &bytes, write_quarantine)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(e.into()),
    }
}

/// F-87: entries stranded in orphan claims, excluding any already
/// merged into `entries` (crash after persist, before claim unlink).
fn orphan_claim_entries(
    data_dir: &Path,
    entries: &[OutboxEntry],
    write_quarantine: bool,
) -> Result<Vec<OutboxEntry>> {
    // F-12: multiset dedup on the verdict alone. seq differs after
    // merge (claims carry spill seq=0), and status/log_index/attempts
    // mutate after delivery (acked, attempts burned, log_index set),
    // so including them re-queues already-merged claims. Each known
    // entry absorbs at most one claim copy, so legitimate duplicate
    // submissions of an identical verdict are not dropped.
    fn key_of(e: &OutboxEntry) -> String {
        // F-35: normalize spelling variants (hex case, principal form)
        // so older/manual claim entries dedup against merged entries.
        let mut v = e.verdict.clone();
        v.commit_sha.make_ascii_lowercase();
        v.findings_hash.make_ascii_lowercase();
        v.reviewer_principal = canonical_principal(&v.reviewer_principal);
        serde_json::to_string(&v).unwrap_or_default()
    }
    let mut known: std::collections::HashMap<String, usize> = std::collections::HashMap::new();
    for e in entries {
        *known.entry(key_of(e)).or_insert(0) += 1;
    }
    // F-22: also dedup against current spill contents — a crash after a
    // restore rename/copy but before claim unlink leaves the same
    // verdicts in both claim and spill; counting spill copies here lets
    // the sweep absorb the claim copy while merge_spill adds spill once.
    match std::fs::read(spill_path(data_dir)) {
        Ok(bytes) => {
            for e in parse_entries_inner(data_dir, "outbox-spill.jsonl", &bytes, false)? {
                *known.entry(key_of(&e)).or_insert(0) += 1;
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    let mut out = Vec::new();
    for claim in orphan_claim_files(data_dir) {
        if is_staging_file(&claim) && !staging_complete(&claim) {
            continue;
        }
        for e in read_claim_entries(data_dir, &claim, write_quarantine)? {
            let k = key_of(&e);
            match known.get_mut(&k) {
                Some(c) if *c > 0 => *c -= 1,
                _ => out.push(e),
            }
        }
    }
    Ok(out)
}

/// F-34: entries recovered from spill/claim files are always pending on
/// creation; force that state so an acked/quarantined copy restored
/// verbatim after a crash is redelivered (canister dedup), never stranded.
fn force_pending(e: &mut OutboxEntry) {
    e.status = "pending".to_string();
    e.log_index = None;
    e.attempts = 0;
}

/// F-87 startup sweep: fold orphan claims into `entries`, persist under
/// the fenced write, then unlink the claims. On persist error the
/// claims stay on disk for the next sweep — entries are never lost.
type ClaimFingerprint = (u64, Option<SystemTime>, u64, u64);
fn claim_fingerprint(path: &Path) -> Option<ClaimFingerprint> {
    use std::os::unix::fs::MetadataExt;
    let m = std::fs::metadata(path).ok()?;
    Some((m.len(), m.modified().ok(), m.dev(), m.ino()))
}
fn claim_unchanged(path: &Path, fp: &ClaimFingerprint) -> bool {
    claim_fingerprint(path).as_ref() == Some(fp)
}

fn sweep_orphan_claims(
    data_dir: &Path,
    entries: &mut Vec<OutboxEntry>,
    lock: &OutboxLock,
) -> Result<()> {
    let claims = orphan_claim_files(data_dir);
    if claims.is_empty() {
        return Ok(());
    }
    // F-6/F-51: fingerprint every claim at enumeration, before reading.
    let fps: Vec<(PathBuf, Option<ClaimFingerprint>)> = claims
        .iter()
        .map(|c| (c.clone(), claim_fingerprint(c)))
        .collect();
    let mut fresh = orphan_claim_entries(data_dir, entries, true)?;
    if !fresh.is_empty() {
        // F-16: compute next seq once, not per entry (was O(n^2)).
        let mut next_seq = entries.iter().map(|x| x.seq).max().map(|m| m.saturating_add(1)).unwrap_or(0);
        for e in fresh.iter_mut() {
            force_pending(e);
            e.seq = next_seq;
            next_seq = next_seq.saturating_add(1);
            entries.push(e.clone());
        }
        write_entries(data_dir, entries, lock)?;
    }
    for (claim, fp) in &fps {
        // Only unlink a claim whose size/mtime/inode are unchanged
        // since enumeration; a claim appended to in the meantime
        // (concurrent submitter) is left for the next sweep, where
        // multiset dedup absorbs any already-merged entries.
        if let Some(fp) = fp {
            if claim_unchanged(claim, fp)
                && !(is_staging_file(claim) && !staging_complete(claim))
            {
                let _ = std::fs::remove_file(claim);
            }
        }
    }
    Ok(())
}

/// Fold spill entries into `entries` (in seq order), persist, then drop
/// the claimed spill file. The spill is claimed by rename under the spill
/// lock so no concurrent append is lost; on any error after the rename
/// the claim is restored to the spill path, never stranded (F-59).
/// F-87: first sweeps orphan claims from a crashed merge, so entries a
/// submitter was told were queued are always recovered.
fn merge_spill(data_dir: &Path, entries: &mut Vec<OutboxEntry>, lock: &OutboxLock) -> Result<()> {
    sweep_orphan_claims(data_dir, entries, lock)?;
    let spill = spill_path(data_dir);
    if !spill.exists() {
        return Ok(());
    }
    let claim = spill.with_file_name(format!("outbox-spill.claim.{}", lock_token()));
    let spilled = {
        let _lock = acquire_spill_lock(data_dir)?;
        match std::fs::rename(&spill, &claim) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(e.into()),
        }
        match std::fs::read(&claim) {
            Ok(bytes) => match parse_entries_lossy(data_dir, "outbox-spill.jsonl", &bytes) {
                Ok(v) => v,
                Err(e) => {
                    let _ = restore_claim_locked(&claim, &spill);
                    return Err(e);
                }
            },
            Err(e) => {
                // F-59: restore the claim on any merge error.
                let _ = restore_claim_locked(&claim, &spill);
                return Err(e.into());
            }
        }
    };
    // F-16: compute next seq once, not per entry (was O(n^2)).
    let mut next_seq = entries.iter().map(|x| x.seq).max().map(|m| m.saturating_add(1)).unwrap_or(0);
    for mut e in spilled {
        force_pending(&mut e);
        e.seq = next_seq;
        next_seq = next_seq.saturating_add(1);
        entries.push(e);
    }
    if let Err(e) = write_entries(data_dir, entries, lock) {
        let _ = restore_claim(data_dir, &claim);
        return Err(e);
    }
    let _ = std::fs::remove_file(&claim);
    Ok(())
}

/// F-10 (round-2): on merge error, persist the parsed entries first
/// (stripping lines `read_entries` already quarantined, as flush F-47
/// does) before propagating, so repeated submit/reset attempts do not
/// write another `*.corrupt.*` copy each time. Persist failures are
/// reported but never mask the original merge error.
fn merge_spill_persisting_on_error(
    data_dir: &Path,
    entries: &mut Vec<OutboxEntry>,
    lock: &OutboxLock,
) -> Result<()> {
    match merge_spill(data_dir, entries, lock) {
        Ok(()) => Ok(()),
        Err(e) => {
            if let Err(pe) = write_entries(data_dir, entries, lock) {
                eprintln!("merge_spill failed ({e:#}); persist after failure failed ({pe:#}); quarantined lines may re-quarantine next attempt");
            }
            Err(e)
        }
    }
}

fn has_flag(args: &[String], name: &str) -> bool {
    args.iter().any(|a| a == name)
}

fn opt_arg(args: &[String], name: &str) -> Result<Option<String>> {
    // F-20/F-21: flag presence is checked separately from its value, so a
    // trailing valueless flag errors instead of looking absent (reset-all
    // for `--seq`, findings-hash-only verify for `--file`).
    if !has_flag(args, name) {
        return Ok(None);
    }
    arg(args, name).map(Some)
}

fn arg(args: &[String], name: &str) -> Result<String> {
    args.windows(2)
        .find(|w| w[0] == name)
        .map(|w| w[1].clone())
        .with_context(|| format!("missing required argument {name}"))
}

/// The reviewer key alone authorizes attestations, and every file this
/// tool creates is forced to 0600 — so refuse any group/other access on
/// the identity file instead of silently accepting a world-readable PEM.
fn open_identity_file(identity_pem: &Path) -> Result<std::fs::File> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    // F-31: O_NOFOLLOW open + fstat on the fd (regular file, owner ==
    // euid, mode owner-only); a symlink or swapped/other-owned file fails.
    let f = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(identity_pem)
        .with_context(|| format!("open identity from {}", identity_pem.display()))?;
    let md = f.metadata()?;
    if !md.is_file() {
        anyhow::bail!("identity file {} is not a regular file", identity_pem.display());
    }
    if md.uid() != unsafe { libc::geteuid() } {
        anyhow::bail!("identity file {} is not owned by the current user", identity_pem.display());
    }
    // F-21: an owner-only mode on one name proves nothing if the same
    // inode is hardlinked at a group/world-readable path elsewhere —
    // reject any extra link instead of trusting this path's mode alone.
    if md.nlink() != 1 {
        anyhow::bail!(
            "identity file {} must have exactly one hard link; got {} (remove extra links)",
            identity_pem.display(),
            md.nlink()
        );
    }
    if md.mode() & 0o077 != 0 {
        anyhow::bail!(
            "identity file {} must be owner-only (mode 0600); got {:04o} (run: chmod 600 {})",
            identity_pem.display(),
            md.mode() & 0o777,
            identity_pem.display()
        );
    }
    Ok(f)
}

fn check_identity_owner_only(identity_pem: &Path) -> Result<()> {
    let _ = open_identity_file(identity_pem)?;
    Ok(())
}

async fn build_agent(url: &str, identity_pem: &Path, allow_local_replica: bool) -> Result<Agent> {
    // F-31: load via /dev/fd/<validated fd> so a symlink swap between
    // check and load cannot redirect to a different file (same inode).
    use std::os::unix::io::AsRawFd;
    let identity_file = open_identity_file(identity_pem)?;
    let fd_path = format!("/dev/fd/{}", identity_file.as_raw_fd());
    let identity = Secp256k1Identity::from_pem_file(&fd_path)
        .with_context(|| format!("load identity from {}", identity_pem.display()))?;
    drop(identity_file);
    let agent = Agent::builder()
        .with_url(url)
        .with_identity(identity)
        .build()?;
    if trusts_root_key_fetch(url, allow_local_replica) {
        agent.fetch_root_key().await?;
    }
    Ok(agent)
}

/// Host part of `url`, parsed with the WHATWG URL parser (the same parsing
/// ic-agent applies): the host is percent-decoded before comparison, so
/// `attacker%2eexample` is seen as `attacker.example`, not as a dotless
/// local name. Trust decisions compare this exact decoded host.
fn url_host(url: &str) -> Option<String> {
    let parsed = url::Url::parse(url).ok()?;
    let host = parsed.host_str()?;
    // F-16: never trim a trailing dot — "localhost." (incl. the
    // percent-decoded form "localhost%2e") can resolve via search
    // domains outside loopback, so it must not compare equal here.
    Some(host.to_ascii_lowercase())
}

/// Trust a host with a plain-HTTP `fetch_root_key` only if it is
/// loopback (`localhost` or a loopback IP). A bare single-label hostname
/// is NOT trusted by default: search domains/DNS can resolve it to an
/// impersonator, which could serve a fake root key and make flush mark
/// forged responses acked. Single-label container/intranet replicas
/// require the explicit `--allow-local-replica` opt-in.
/// `localhost.evil.example` and percent-encoded lookalikes such as
/// `attacker%2eexample` are never local. Unparseable URLs fail closed.
fn raw_host_has_percent(url: &str) -> bool {
    // F-30: fail closed on percent-encoded hosts: url_host decodes them
    // (%6c%6fcalhost -> localhost) but the dialer may resolve the raw
    // encoding differently, so trust must not rest on the decoded form.
    let Some(rest) = url.split("://").nth(1) else { return true };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let hostport = authority.rsplit('@').next().unwrap_or(authority);
    let host = if let Some(end) = hostport.strip_prefix('[').and_then(|h| h.find(']')) {
        &hostport[1..=end]
    } else {
        hostport.split(':').next().unwrap_or(hostport)
    };
    host.contains('%')
}

fn is_local_url(url: &str) -> bool {
    if raw_host_has_percent(url) {
        return false;
    }
    match url_host(url) {
        Some(h) => {
            h == "localhost"
                // `host_str` keeps the brackets around an IPv6 literal.
                || h.trim_start_matches('[')
                    .trim_end_matches(']')
                    .parse::<std::net::IpAddr>()
                    .map(|ip| ip.is_loopback())
                    .unwrap_or(false)
        }
        None => false,
    }
}

fn trusts_root_key_fetch(url: &str, allow_local_replica: bool) -> bool {
    // F-40/F-23: loopback root-key fetch requires the explicit opt-in,
    // and ONLY loopback is ever trusted — a dotless single-label host
    // (replica/intranet) is impersonable via DNS/search domains, so
    // `--allow-local-replica` must not fetch a root key from it over
    // plain http (ic-agent would then trust that key for all replies).
    allow_local_replica && is_local_url(url)
}

/// F-61/F-10: verify `index` by walking bounded `verify_attestation_range`
/// windows (<=100 entries each, matching the canister cap) to the tip,
/// instead of one unbounded `verify_attestation[_full]` walk that traps
/// on long logs. F-17: the canister anchors an empty expected root
/// only at the tip (certified ROOT); intermediate windows must pass
/// the window end root explicitly, chained to a final tip window.
/// F-28: consistent `(count, root)` snapshot from the canister's single
/// `chain_snapshot` query, which reads both fields within one execution.
/// The previous count/root/count re-read could still pair a count with a
/// root from a different log state: a reconcile/fork can rewrite ROOT
/// while COUNT stays the same, and an append followed by a truncating
/// reconcile can return COUNT to its first-read value under a new root —
/// neither is detectable by re-reading count alone, and either could
/// make the snapshot (and the post-failure "still current" comparison in
/// `verify_chain`) certify against a pair that never coexisted.
async fn fetch_chain_snapshot(agent: &Agent, canister: &Principal) -> Result<(u64, String)> {
    // The canister's `(u64, String)` return is two candid values, not one record.
    let bytes = agent.query(canister, "chain_snapshot").call().await?;
    let snap = decode_chain_snapshot(&bytes)?;
    // F-3/F-8: do not bail Err on a corrupt tip — the canister snapshot
    // now reports the clean tip, and when the count still includes a
    // corrupt tip the windows below fail closed as Ok(false) (matching
    // canister verify_attestation), not an inconclusive anyhow Err.
    // A corrupt record in a middle window likewise fails its window.
    Ok(snap)
}

// F-33 (round-3): intermediate windows pass an explicit end root
// fetched by query (`get_attestation(end-1).entry_hash`). The canister
// recomputes the window from its stored predecessor root to that exact
// root inside consensus; canonical membership comes from chaining
// every consecutive window to the final tip window (empty root ->
// certified ROOT cell), all under a stable snapshot. Empty roots for
// intermediate windows failed forever when the checkpoint anchor
// lagged beyond one bounded walk and no write was advancing it —
// verify is read-only, so a quiescent long log was unverifiable.
fn decode_chain_snapshot(reply: &[u8]) -> Result<(u64, String)> {
    Ok(Decode!(reply, u64, String)?)
}

/// F-48: an intermediate window end root must come from a present,
/// well-indexed record. Missing/corrupt (the canister hides corrupt
/// records as `None`) fails closed as Err (inconclusive verify) —
/// never as an empty root, which the caller cannot distinguish from
/// a valid untied window.
fn end_root_or_bail(rec: Option<Attestation>, end: u64) -> Result<String> {
    let idx = end.checked_sub(1).context("fetch_end_root: end=0")?;
    let r = rec.with_context(|| format!("fetch_end_root: no attestation at index {idx} (missing/corrupt); cannot pin intermediate window end {end}"))?;
    anyhow::ensure!(r.log_index == idx && !r.entry_hash.is_empty(), "fetch_end_root: record at {idx} has wrong index/empty hash; cannot pin intermediate window end {end}");
    Ok(r.entry_hash)
}

async fn fetch_end_root(agent: &Agent, canister: &Principal, end: u64, cnt: u64, root: &str) -> Result<String> {
    if end >= cnt {
        return Ok(root.to_string());
    }
    let bytes = agent.query(canister, "get_attestation").with_arg(Encode!(&(end - 1))?).call().await?;
    let rec = Decode!(bytes.as_slice(), Option<Attestation>)?;
    end_root_or_bail(rec, end)
}

/// F-36: outcome of one walk against the snapshot it started from.
/// A walk that fails, or passes, against a snapshot that has since
/// changed proves nothing about the current tip — retry; only a stable
/// snapshot yields a verdict.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum ChainWalkOutcome {
    Verified,
    Rejected,
    Retry,
}

fn chain_walk_outcome(walk_ok: bool, snapshot_stable: bool) -> ChainWalkOutcome {
    match (walk_ok, snapshot_stable) {
        (true, true) => ChainWalkOutcome::Verified,
        (false, true) => ChainWalkOutcome::Rejected,
        _ => ChainWalkOutcome::Retry,
    }
}

/// F-15: only a tip-window failure under a stable snapshot is a
/// rejection. An intermediate-window failure (uncertified end root, or
/// a window the canister cannot tie to tip/anchor yet) is inconclusive
/// (retry/Err), never a false rejection.
fn window_outcome(walk_ok: bool, is_tip_window: bool, snapshot_stable: bool) -> ChainWalkOutcome {
    match (walk_ok, snapshot_stable) {
        (true, true) => ChainWalkOutcome::Verified,
        (false, true) if is_tip_window => ChainWalkOutcome::Rejected,
        _ => ChainWalkOutcome::Retry,
    }
}

/// F-8: first-window certified check under snapshot stability, like
/// `verify_chain`. A snapshot fetched before `fetch_entry_hash` may be
/// stale by the bounded call (log grew), making the end root mismatch
/// and falsely rejecting; retry while the snapshot keeps changing and
/// only a stable snapshot yields a verdict. Exhaustion is Err
/// (inconclusive), never a false rejection.
async fn verify_first_window<F>(
    agent: &Agent,
    canister: &Principal,
    index: u64,
    method: &str,
    make_arg: F,
) -> Result<bool>
where
    F: Fn(u64, String) -> Result<Vec<u8>>,
{
    let mut last_stable_failure = false;
    for _attempt in 0..5 {
        last_stable_failure = false;
        let (cnt, root) = fetch_chain_snapshot(agent, canister).await?;
        if index >= cnt {
            if fetch_chain_snapshot(agent, canister).await? == (cnt, root) {
                return Ok(false);
            }
            continue;
        }
        let end = window_end(index, cnt);
        let end_root = fetch_end_root(agent, canister, end, cnt, &root).await?;
        // F-78: re-read snapshot immediately before the call; classify
        // is_tip_window against THIS snapshot, not the stale one the
        // end was computed from (log may have grown during end-root fetch).
        let (cnt_now, root_now) = fetch_chain_snapshot(agent, canister).await?;
        if (cnt_now, root_now.clone()) != (cnt, root.clone()) {
            continue;
        }
        let arg = make_arg(end, end_root)?;
        let b = agent.update(canister, method).with_arg(arg).call_and_wait().await?;
        let ok = Decode!(b.as_slice(), bool)?;
        let stable = fetch_chain_snapshot(agent, canister).await? == (cnt, root);
        if stable && !ok {
            last_stable_failure = true;
        }
        match window_outcome(ok, end == cnt_now, stable) {
            ChainWalkOutcome::Verified => return Ok(true),
            ChainWalkOutcome::Rejected => return Ok(false),
            ChainWalkOutcome::Retry => continue,
        }
    }
    // F-78: exhausted retries under a stable snapshot with a failing
    // window are a genuine rejection (Ok(false)), not masked Err;
    // only a snapshot that kept changing stays inconclusive (Err).
    if last_stable_failure {
        return Ok(false);
    }
    anyhow::bail!(
        "verify: inconclusive after 5 attempts (snapshot kept changing, or intermediate windows failed under a stable snapshot — possible fork/tamper or lagging replica); NOT verified — treat as failed/alert and retry verify"
    )
}

async fn verify_chain(agent: &Agent, canister: &Principal, index: u64) -> Result<bool> {
    // F-91/F-36: retry the whole walk when the log grew (or a lagging
    // replica moved) under the snapshot. Intermediate end roots come
    // from uncertified queries, but each is checked inside consensus
    // against the recomputed canonical window and the final window
    // anchors to the certified ROOT; the post-walk snapshot re-read
    // (stable required for both pass and fail) keeps a stale pairing
    // from certifying. Exhausted retries are inconclusive (Err,
    // retry verify), never a false rejection.
    let mut last_stable_failure = false;
    for _attempt in 0..5 {
        let (count, root) = fetch_chain_snapshot(agent, canister).await?;
        if index >= count {
            // F-9 (round-2): mirror verify_first_window — a stable
            // snapshot with index past the tip is a plain rejection
            // (Ok(false)), not retry-then-Err inconclusive.
            if fetch_chain_snapshot(agent, canister).await? == (count, root) {
                return Ok(false);
            }
            continue;
        }
        let mut start = index;
        let mut ok = true;
        let mut inconclusive = false;
        while start < count {
            let end = window_end(start, count);
            // F-33: explicit end root per window (tip window: snapshot
            // root); every window must pass and the tip window ties to
            // ROOT, under the stable-snapshot check below.
            let expected_end_root = fetch_end_root(agent, canister, end, count, &root).await?;
            let bytes = agent
                .update(canister, "verify_attestation_range")
                .with_arg(Encode!(&start, &end, &expected_end_root)?)
                .call_and_wait()
                .await?;
            if !Decode!(bytes.as_slice(), bool)? {
                // F-15: intermediate failures are inconclusive (fork
                // replica or untied/lagging-checkpoint window), only a
                // tip-window failure rejects.
                if end < count {
                    // F-15: keep walking to the tip window in this
                    // attempt instead of aborting the whole walk at
                    // the first intermediate (anchor-tie) failure.
                    inconclusive = true;
                    start = end;
                    continue;
                }
                ok = false;
                break;
            }
            start = end;
        }
        let stable = fetch_chain_snapshot(agent, canister).await? == (count, root);
        // F-78: a tip-window failure under a stable snapshot rejects
        // even when an earlier intermediate window also failed;
        // inconclusive only when tip passed (or snapshot unstable).
        let outcome = if inconclusive && ok {
            ChainWalkOutcome::Retry
        } else {
            chain_walk_outcome(ok, stable)
        };
        if stable && !ok {
            last_stable_failure = true;
        } else {
            last_stable_failure = false;
        }
        match outcome {
            ChainWalkOutcome::Verified => return Ok(true),
            ChainWalkOutcome::Rejected => return Ok(false),
            ChainWalkOutcome::Retry => continue,
        }
    }
    // F-78: stable-snapshot failures exhausted = rejection, not Err mask.
    if last_stable_failure {
        return Ok(false);
    }
    anyhow::bail!(
        "verify: inconclusive after 5 attempts (snapshot kept changing); NOT verified — treat as failed/alert and retry verify"
    )
}

#[tokio::main]
async fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let cmd = args.first().map(|s| s.as_str()).unwrap_or("");
    match cmd {
        "submit" => {
            let data_dir = PathBuf::from(arg(&args, "--data-dir")?);
            let file = arg(&args, "--file")?;
            let mut verdict: AttestationInput =
                serde_json::from_str(&std::fs::read_to_string(&file)?)
                    .with_context(|| format!("parse verdict file {file}"))?;
            // Reject verdicts the canister would trap on before queueing;
            // otherwise they sit pending forever, failing every flush.
            if let Err(e) = validate_input(&verdict) {
                anyhow::bail!("invalid verdict file {file}: {e}");
            }
            normalize_input(&mut verdict);
            // Bounded wait only: a flush holding the lock across a stuck
            // network call refreshes it via heartbeat, so the stale rule
            // may never fire. On timeout, queue locally to the spill file
            // (merged by the next flush) instead of blocking Forge.
            let entry = OutboxEntry {
                seq: 0,
                status: "pending".to_string(),
                verdict,
                log_index: None,
                attempts: 0,
            };
            match acquire_lock_with_timeout(&data_dir, std::time::Duration::from_secs(2))? {
                Some(_lock) => {
                    let mut entries = read_entries(&data_dir)?;
                    _lock.assert_held()?;
                    // F-58: merge any pending spill under this lock before
                    // assigning seq, so this entry can never queue ahead
                    // of an earlier spilled entry.
                    merge_spill_persisting_on_error(&data_dir, &mut entries, &_lock)?;
                    let seq = entries.iter().map(|e| e.seq).max().map(|m| m.saturating_add(1)).unwrap_or(0);
                    entries.push(OutboxEntry { seq, ..entry });
                    write_entries(&data_dir, &entries, &_lock)?;
                    // Fire-and-forget: no network was touched.
                    println!("queued seq={seq} (local outbox only; run flush to deliver)");
                }
                None => {
                    append_spill_entry(&data_dir, &entry)?;
                    println!("queued to local spill (lock busy; next flush will deliver)");
                }
            }
            Ok(())
        }
        "pending" => {
            let data_dir = PathBuf::from(arg(&args, "--data-dir")?);
            // F-20: read-only listing — never quarantine (write files)
            // without holding the lock; corrupt lines are skipped.
            let mut entries = read_entries_readonly(&data_dir)?;
            // F-33: resolve orphan claims against the base entries BEFORE
            // extending with spill — orphan_claim_entries counts the
            // spill file itself once, so extending first double-counted
            // spill copies and could absorb a legitimate duplicate
            // verdict present only in an orphan claim.
            // F-87: count orphan-claim entries recovered on next flush.
            let orphans = orphan_claim_entries(&data_dir, &entries, false)?;
            entries.extend(read_spill_entries_readonly(&data_dir)?);
            entries.extend(orphans);
            let pending = entries.iter().filter(|e| e.status == "pending").count();
            println!("entries={} pending={}", entries.len(), pending);
            Ok(())
        }
        "flush" => {
            let data_dir = PathBuf::from(arg(&args, "--data-dir")?);
            let url = arg(&args, "--url")?;
            let canister = Principal::from_text(arg(&args, "--canister")?)?;
            let identity = PathBuf::from(arg(&args, "--identity")?);
            let allow_local_replica = has_flag(&args, "--allow-local-replica");
            // F-42 (round-4): flush exits 0 on every other failure
            // (entries stay pending); a 120s lock-busy bail must not
            // propagate out of main as a nonzero exit either.
            let _lock = match acquire_lock(&data_dir) {
                Ok(l) => l,
                Err(e) => {
                    eprintln!("flush: outbox lock unavailable ({e:#}); entries stay pending");
                    return Ok(());
                }
            };
            // Like every other flush failure, a local read/quarantine-write
            // failure leaves entries pending and exits 0.
            let mut entries = match read_entries(&data_dir) {
                Ok(e) => e,
                Err(e) => {
                    eprintln!("flush: outbox read unavailable ({e:#}); entries stay pending");
                    return Ok(());
                }
            };
            // F-47: the locked `read_entries` above quarantines corrupt
            // lines on every read. Every early exit below must persist the
            // parsed entries (`write_entries`) before returning, stripping
            // those preserved lines from outbox.jsonl once — otherwise each
            // repeated flush writes another `*.corrupt.*` copy of the same
            // lines indefinitely. Persist failures are reported but never
            // change the fire-and-forget exit-0 contract.
            if let Err(e) = merge_spill(&data_dir, &mut entries, &_lock) {
                eprintln!("flush: spill merge unavailable ({e:#}); entries stay pending");
                if let Err(pe) = write_entries(&data_dir, &entries, &_lock) {
                    eprintln!("flush: persist after spill merge failure failed ({pe:#}); quarantined lines may re-quarantine next flush");
                }
                return Ok(());
            }
            // F-52: deliver in seq order regardless of vec/file order
            // (manual edits or a restored claim must not reorder).
            entries.sort_by_key(|e| e.seq);
            if !entries.iter().any(|e| e.status == "pending") {
                println!("flush: nothing pending");
                if let Err(pe) = write_entries(&data_dir, &entries, &_lock) {
                    eprintln!("flush: persist (nothing pending) failed ({pe:#}); quarantined lines may re-quarantine next flush");
                }
                return Ok(());
            }
            let agent = match build_agent(&url, &identity, allow_local_replica).await {
                Ok(a) => a,
                Err(e) => {
                    // Chain unreachable: degrade, never halt the caller.
                    eprintln!("flush: agent unavailable ({e:#}); entries stay pending");
                    if let Err(pe) = write_entries(&data_dir, &entries, &_lock) {
                        eprintln!("flush: persist (agent unavailable) failed ({pe:#}); quarantined lines may re-quarantine next flush");
                    }
                    return Ok(());
                }
            };
            // F-76/F-89: delivery identity for the reviewer pre-check.
            // A fetch failure is transient: bail without burning attempts.
            let identity_principal = match agent.get_principal() {
                Ok(p) => p.to_text(),
                Err(e) => {
                    eprintln!("flush: delivery identity unavailable ({e:#}); entries stay pending (no attempt burned)");
                    if let Err(pe) = write_entries(&data_dir, &entries, &_lock) {
                        eprintln!("flush: persist (identity unavailable) failed ({pe:#}); quarantined lines may re-quarantine next flush");
                    }
                    return Ok(());
                }
            };
            let mut delivered = 0usize;
            let mut failed = 0usize;
            let mut lock_lost = false;
            // Per-entry failures (encode/decode/delivery) never abort the
            // loop, and each ack is persisted immediately so a crash or a
            // later entry's failure cannot resubmit already-acked entries.
            // The canister also dedups identical resubmissions.
            for idx in 0..entries.len() {
                // Fencing: a stale holder (lease reclaimed while suspended)
                // must abort before delivering or writing anything further.
                if let Err(e) = _lock.assert_held() {
                    eprintln!("flush: lock lost ({e:#}); aborting, entries stay pending");
                    lock_lost = true;
                    break;
                }
                let (seq, verdict) = (entries[idx].seq, entries[idx].verdict.clone());
                if entries[idx].status != "pending" {
                    continue;
                }
                // F-76: pre-check reviewer vs delivery identity; a mismatch
                // can never attest on-chain, so count it as a failed attempt
                // instead of trapping every flush at the head of the queue.
                if !reviewer_matches_identity(&verdict.reviewer_principal, &identity_principal) {
                    // F-30/F-32: per-entry failure — record/persist the attempt
                    // and stop to preserve seq order (below) unless quarantined.
                    // Quarantined after MAX_DELIVERY_ATTEMPTS (recoverable
                    // via `reset` with the reviewer identity).
                    failed += 1;
                    let quarantined = record_delivery_failure(&mut entries[idx], FailureKind::Counted);
                    eprintln!("flush: seq={seq} reviewer != delivery identity; attempts={} quarantined={quarantined}, stopping to preserve order unless quarantined (retry with the reviewer identity or reset)", entries[idx].attempts);
                    if let Err(e) = write_entries(&data_dir, &entries, &_lock) {
                        eprintln!("flush: seq={seq} attempt persist failed ({e:#}); aborting (lock lost)");
                        lock_lost = true;
                        break;
                    }
                    // F-8 (round-2): preserve seq order — stop unless quarantined.
                    if flush_should_stop(quarantined) {
                        break;
                    }
                    continue;
                }
                let encoded = match Encode!(&verdict) {
                    Ok(b) => b,
                    Err(e) => {
                        // F-89: an unencodable verdict is permanent.
                        failed += 1;
                        let quarantined = record_delivery_failure(&mut entries[idx], FailureKind::Permanent);
                        eprintln!("flush: seq={seq} encode failed ({e}); attempts={} quarantined={quarantined}", entries[idx].attempts);
                        // F-32: persist the quarantine before continue/break,
                        // like every other failure path — a crash here must
                        // not resurrect the entry as pending attempts=0.
                        if let Err(pe) = write_entries(&data_dir, &entries, &_lock) {
                            eprintln!("flush: seq={seq} encode-quarantine persist failed ({pe:#}); aborting (lock lost)");
                            lock_lost = true;
                            break;
                        }
                        if quarantined {
                            continue;
                        }
                        break;
                    }
                };
                // F-35 (round-3): overall per-call network deadline. Without
                // it a wedged-but-heartbeating flush holds the outbox lock
                // forever (heartbeat refreshes mtime while the main thread
                // is stuck in call_and_wait), starving every later flush.
                // F-49: re-fence immediately before the network side
                // effect, not only at loop top: a lease reclaimed while
                // this holder encoded the entry must not deliver. (A
                // call already in flight when the lease is reclaimed
                // may still land; canister dedup makes that safe, and
                // the per-ack persist fence stops any further delivery.)
                if let Err(e) = _lock.assert_held() {
                    eprintln!("flush: lock lost before delivery ({e:#}); aborting, entries stay pending");
                    lock_lost = true;
                    break;
                }
                let delivery = tokio::time::timeout(
                    std::time::Duration::from_secs(120),
                    agent.update(&canister, "attest").with_arg(encoded).call_and_wait(),
                )
                .await;
                match delivery {
                    Ok(Ok(bytes)) => match Decode!(bytes.as_slice(), Result<u64, AttestError>) {
                        Ok(Ok(log_index)) => {
                            entries[idx].status = "acked".to_string();
                            entries[idx].log_index = Some(log_index);
                            delivered += 1;
                            println!("flush: seq={seq} acked log_index={log_index}");
                            if let Err(e) = write_entries(&data_dir, &entries, &_lock) {
                                eprintln!("flush: seq={seq} ack persist failed ({e:#}); aborting (lock lost)");
                                lock_lost = true;
                                break;
                            }
                        }
                        Ok(Err(ae)) => {
                            // F-45: structured canister rejection. Transient
                            // kinds (delisted/quota/cap/inconclusive) stay
                            // pending WITHOUT burning an attempt; permanent
                            // kinds quarantine immediately. Persist + stop
                            // to preserve seq order unless quarantined.
                            failed += 1;
                            let quarantined = record_delivery_failure(&mut entries[idx], classify_attest_error(&ae));
                            eprintln!("flush: seq={seq} attest rejected {ae:?}; attempts={} quarantined={quarantined}, stopping to preserve order unless quarantined", entries[idx].attempts);
                            if let Err(e) = write_entries(&data_dir, &entries, &_lock) {
                                eprintln!("flush: seq={seq} rejection persist failed ({e:#}); aborting (lock lost)");
                                lock_lost = true;
                                break;
                            }
                            if flush_should_stop(quarantined) {
                                break;
                            }
                            continue;
                        }
                        Err(e) => {
                            // F-19: decode failure may be a transient
                            // malformed replica response or a version
                            // mismatch affecting all entries — never
                            // quarantine (the verdict may already be
                            // attested; canister dedup makes retry safe).
                            // F-30/F-32: count/persist the attempt and stop
                            // to preserve seq order unless quarantined at
                            // the cap. Retry is safe (canister dedup) if it did attest.
                            failed += 1;
                            let quarantined = record_delivery_failure(&mut entries[idx], FailureKind::Counted);
                            eprintln!("flush: seq={seq} decode failed ({e}); attempts={} quarantined={quarantined}, stopping to preserve order unless quarantined", entries[idx].attempts);
                            if let Err(e) = write_entries(&data_dir, &entries, &_lock) {
                                eprintln!("flush: seq={seq} attempt persist failed ({e:#}); aborting (lock lost)");
                                lock_lost = true;
                                break;
                            }
                            // F-8 (round-2): preserve seq order — stop unless quarantined.
                            if flush_should_stop(quarantined) {
                                break;
                            }
                            continue;
                        }
                    },
                    Ok(Err(e)) => {
                        // F-52: Counted — burns one attempt per flush; flush
                        // stops to preserve order until quarantined at the
                        // cap, then continues to later seqs (reset recovers it).
                        failed += 1;
                        let quarantined = record_delivery_failure(&mut entries[idx], classify_delivery_error(&e.to_string()));
                        eprintln!("flush: seq={seq} delivery failed ({e}); attempts={} quarantined={quarantined}, stopping to preserve order unless quarantined (F-41/F-52)", entries[idx].attempts);
                        // F-22: persist the burned attempt immediately,
                        // before break/continue, so a kill here cannot
                        // resurrect it unburned.
                        if let Err(pe) = write_entries(&data_dir, &entries, &_lock) {
                            eprintln!("flush: seq={seq} attempt persist failed ({pe:#}); aborting (lock lost)");
                            lock_lost = true;
                            break;
                        }
                        if quarantined {
                            continue;
                        }
                        break;
                    }
                    Err(_elapsed) => {
                        // F-35: deadline hit — counted like a delivery failure
                        // (canister dedup makes retry safe if it did attest),
                        // persisted, then stop unless quarantined. The lock
                        // is released when flush returns instead of wedging.
                        failed += 1;
                        let quarantined = record_delivery_failure(&mut entries[idx], FailureKind::Counted);
                        eprintln!("flush: seq={seq} delivery timed out after 120s; attempts={} quarantined={quarantined}, stopping to preserve order unless quarantined", entries[idx].attempts);
                        if let Err(pe) = write_entries(&data_dir, &entries, &_lock) {
                            eprintln!("flush: seq={seq} attempt persist failed ({pe:#}); aborting (lock lost)");
                            lock_lost = true;
                            break;
                        }
                        if quarantined {
                            continue;
                        }
                        break;
                    }
                }
            }
            // Final persist is fenced exactly like per-ack writes: never
            // rename over a successor's outbox.jsonl from a stale snapshot.
            if !lock_lost {
                if let Err(e) = write_entries(&data_dir, &entries, &_lock) {
                    eprintln!("flush: final persist failed ({e:#}); acked seqs may resubmit and dedup on-chain");
                }
            }
            println!("flush: delivered={delivered} failed={failed}");
            Ok(())
        }
        "verify" => {
            let url = arg(&args, "--url")?;
            let canister = Principal::from_text(arg(&args, "--canister")?)?;
            let identity = PathBuf::from(arg(&args, "--identity")?);
            let index: u64 = arg(&args, "--index")?.parse()?;
            let findings_hash = arg(&args, "--findings-hash")?;
            let agent = build_agent(&url, &identity, has_flag(&args, "--allow-local-replica")).await?;
            let bytes = agent
                .query(&canister, "get_attestation")
                .with_arg(Encode!(&index)?)
                .call()
                .await?;
            let record = Decode!(bytes.as_slice(), Option<Attestation>)?;
            match record {
                None => {
                    println!("verify: FAIL no attestation at index {index}");
                    std::process::exit(1);
                }
                Some(r) => {
                    println!(
                        "readback: index={} repo={} pr={} commit={} score={} verdict={} entry_hash={}",
                        r.log_index, r.repo, r.pr, r.commit_sha, r.score, r.verdict, r.entry_hash
                    );
                    // F-42: uncertified query must at least match the
                    // caller-supplied values before the certified bool is trusted.
                    if r.log_index != index
                        || !r.findings_hash.eq_ignore_ascii_case(&findings_hash)
                    {
                        eprintln!("verify: FAIL readback index/findings_hash mismatch vs expected");
                        std::process::exit(1);
                    }
                    // F-90: default path binds the submitting identity too.
                    if canonical_principal(&r.attested_by) != canonical_principal(&r.reviewer_principal) {
                        eprintln!("verify: FAIL attested_by != reviewer_principal");
                        std::process::exit(1);
                    }
                    // Optional --file <verdict.json>: binds every expected
                    // field via the certified full check (F-34).
                    let expected_file = opt_arg(&args, "--file")?;
                    let ok = if let Some(file) = expected_file {
                        let mut exp: AttestationInput = serde_json::from_str(&std::fs::read_to_string(&file)?)
                            .with_context(|| format!("parse verdict file {file}"))?;
                        normalize_input(&mut exp);
                        // F-79: local readback must match every expected
                        // field incl. attested_by == reviewer_principal.
                        if !readback_matches_expected(&r, &exp) {
                            eprintln!("verify: FAIL readback fields mismatch vs {file}");
                            std::process::exit(1);
                        }
                        // F-79: certified full-field check inside consensus
                        // for the first window (`verify_attestation_full_bounded`
                        // incl. attested_by check), then bounded range windows
                        // chained to the tip root (F-61/F-78).
                        // F-8: first window under snapshot stability
                        // (explicit end root per F-37; retry on growth).
                        let certified_full = verify_first_window(
                            &agent,
                            &canister,
                            index,
                            "verify_attestation_full_bounded",
                            |end, end_root| Ok(Encode!(&index, &exp, &end, &end_root)?),
                        )
                        .await?;
                        certified_full && verify_chain(&agent, &canister, index).await?
                    } else {
                        // F-1: bind findings_hash inside consensus for
                        // the first window (`verify_attestation_bounded`),
                        // not only against the uncertified readback above;
                        // range windows then chain to the tip root.
                        // F-8: first window under snapshot stability.
                        let certified_bounded = verify_first_window(
                            &agent,
                            &canister,
                            index,
                            "verify_attestation_bounded",
                            |end, end_root| {
                                Ok(Encode!(&index, &findings_hash, &end, &end_root)?)
                            },
                        )
                        .await?;
                        certified_bounded && verify_chain(&agent, &canister, index).await?
                    };
                    println!("verify_attestation (certified update call): {ok}");
                    if !ok {
                        std::process::exit(1);
                    }
                    Ok(())
                }
            }
        }
        "reset" => {
            // F-89: un-quarantine entries (all, or --seq <n>) after fixing the cause.
            let data_dir = PathBuf::from(arg(&args, "--data-dir")?);
            let seq: Option<u64> = opt_arg(&args, "--seq")?.map(|s| s.parse()).transpose()?;
            let _lock = acquire_lock(&data_dir)?;
            let mut entries = read_entries(&data_dir)?;
            merge_spill_persisting_on_error(&data_dir, &mut entries, &_lock)?;
            let mut n = 0usize;
            for e in entries.iter_mut() {
                if seq.map(|s| s == e.seq).unwrap_or(true) && reset_entry(e) {
                    n += 1;
                }
            }
            write_entries(&data_dir, &entries, &_lock)?;
            println!("reset: unquarantined={n}");
            Ok(())
        }
        _ => {
            eprintln!("usage: submit|flush|verify|pending|reset (see file header)");
            std::process::exit(2);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> AttestationInput {
        AttestationInput {
            repo: "local/forge-icp-drill".to_string(),
            pr: 3,
            commit_sha: "a".repeat(40),
            reviewer_principal: "7nnh4-i2ofs-jmnjh-mutdi-ualnq-ig6ki-7h7w3-cpnt7-dweze-ubzph-7q"
                .to_string(),
            score: "4/5".to_string(),
            verdict: "changes-requested".to_string(),
            findings_hash: "a".repeat(64),
            ci_run_id: "phase0-drill".to_string(),
        }
    }

    #[test]
    fn validate_input_accepts_sample_and_rejects_each_rule() {
        assert!(validate_input(&sample()).is_ok());
        assert!(validate_input(&AttestationInput {
            commit_sha: "b".repeat(64),
            ..sample()
        })
        .is_ok());
        let cases: Vec<Box<dyn Fn(&mut AttestationInput)>> = vec![
            Box::new(|i| i.repo = String::new()),
            Box::new(|i| i.repo = "x".repeat(129)),
            Box::new(|i| i.repo = "bad\u{1}repo".to_string()),
            Box::new(|i| i.reviewer_principal = String::new()),
            Box::new(|i| i.reviewer_principal = "aaaaa-aa".to_string()), // F-27 management principal
            Box::new(|i| i.reviewer_principal = "2vxsx-fae".to_string()), // anonymous
            Box::new(|i| i.reviewer_principal = "x".repeat(129)),
            Box::new(|i| i.score = String::new()),
            Box::new(|i| i.score = "x".repeat(17)),
            Box::new(|i| i.score = "4/5\n".to_string()),
            Box::new(|i| i.verdict = String::new()),
            Box::new(|i| i.verdict = "x".repeat(33)),
            Box::new(|i| i.ci_run_id = String::new()),
            Box::new(|i| i.ci_run_id = "x".repeat(129)),
            Box::new(|i| i.commit_sha = "drill-fixture-0003".to_string()),
            Box::new(|i| i.commit_sha = "g".repeat(40)),
            Box::new(|i| i.commit_sha = "a".repeat(41)),
            Box::new(|i| i.findings_hash = "a".repeat(63)),
            Box::new(|i| i.findings_hash = "z".repeat(64)),
            Box::new(|i| i.score = "9/9".to_string()),
            Box::new(|i| i.verdict = "approved".to_string()),
        ];
        for mutate in cases {
            let mut bad = sample();
            mutate(&mut bad);
            assert!(validate_input(&bad).is_err(), "must reject {bad:?}");
        }
    }

    #[test]
    fn is_local_url_uses_decoded_exact_host() {
        for u in [
            "http://127.0.0.1:8000/",
            "http://[::1]:8000/",
            "http://LOCALHOST:8000/",
            "http://localhost:8000/",
        ] {
            assert!(is_local_url(u), "must be local: {u}");
        }
        for u in [
            // Single-label names are not trusted by default (search-domain /
            // DNS impersonation); they need --allow-local-replica.
            "http://replica:8000/",
            "http://localhost.evil.example/",
            "http://localhost.:8000/",
            "http://localhost%2e:8000/",
            "http://attacker%2eexample/",
            "http://attacker%2Eexample:8000/",
            "http://%6c%6fcalhost:8000/",
            "https://ic0.app/",
            "http://[fd00::1]:8000/",
            "http://0.0.0.0:8000/",
            "not a url",
        ] {
            assert!(!is_local_url(u), "must not be local: {u}");
            assert!(!trusts_root_key_fetch(u, false), "no trust by default: {u}");
        }
        assert!(!trusts_root_key_fetch("http://127.0.0.1:8000/", false), "F-40 loopback needs opt-in");
        assert!(!trusts_root_key_fetch("http://replica:8000/", true), "F-23: single-label hosts never trusted");
        assert!(!trusts_root_key_fetch("http://intranet:8000/", true), "F-23: single-label hosts never trusted");
        assert!(trusts_root_key_fetch("http://127.0.0.1:8000/", true));
        assert!(!trusts_root_key_fetch("http://localhost.evil.example/", true));
        assert_eq!(
            url_host("http://attacker%2eexample:8000/").as_deref(),
            Some("attacker.example")
        );
    }

    #[test]
    fn normalize_input_lowercases_hex_digests() {
        let mut v = sample();
        v.commit_sha = "ABCDEF".repeat(10).chars().take(40).collect();
        v.findings_hash = "AB".repeat(32);
        normalize_input(&mut v);
        assert_eq!(v.commit_sha, "abcdef".repeat(10).chars().take(40).collect::<String>());
        assert_eq!(v.findings_hash, "ab".repeat(32));
    }

    fn temp_data_dir(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!("forge-outbox-{tag}-{}", lock_token()))
    }

    #[test]
    fn lock_drop_removes_only_own_token() {
        let dir = temp_data_dir("own");
        let lock = acquire_lock(&dir).unwrap();
        drop(lock);
        assert!(!dir.join("outbox.lock").exists());
        let _ = std::fs::remove_dir_all(&dir);

        let dir = temp_data_dir("other");
        let lock = acquire_lock(&dir).unwrap();
        std::fs::write(dir.join("outbox.lock"), "other-token").unwrap();
        drop(lock);
        assert!(dir.join("outbox.lock").exists(), "successor lock must survive");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn submit_lock_wait_is_bounded_and_spill_merges() {
        let dir = temp_data_dir("spill");
        let held = acquire_lock(&dir).unwrap();
        // Bounded acquire times out instead of hanging behind the holder.
        let got = acquire_lock_with_timeout(&dir, std::time::Duration::from_millis(200)).unwrap();
        assert!(got.is_none(), "bounded acquire must not block indefinitely");
        // Spill append needs no lock; flush-side merge folds it in under lock.
        append_spill_entry(
            &dir,
            &OutboxEntry { seq: 0, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 },
        )
        .unwrap();
        drop(held);
        let lock = acquire_lock(&dir).unwrap();
        let mut entries = read_entries(&dir).unwrap();
        merge_spill(&dir, &mut entries, &lock).unwrap();
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].seq, 0);
        assert!(!spill_path(&dir).exists());
        drop(lock);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn orphan_claim_swept_on_merge() {
        // F-87: crash left a claim; merge must recover its entries.
        let dir = temp_data_dir("orphan");
        let entry = OutboxEntry { seq: 0, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 };
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("outbox-spill.claim.999"), format!("{}\n", serde_json::to_string(&entry).unwrap())).unwrap();
        let lock = acquire_lock(&dir).unwrap();
        let mut entries = Vec::new();
        merge_spill(&dir, &mut entries, &lock).unwrap();
        assert_eq!(entries.len(), 1);
        assert!(orphan_claim_files(&dir).is_empty(), "claim must be consumed");
        drop(lock);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn claim_fingerprint_detects_append() {
        // F-6: sweep must not unlink a claim that changed since enumeration.
        let dir = temp_data_dir("claimfp");
        std::fs::create_dir_all(&dir).unwrap();
        let claim = dir.join("outbox-spill.claim.999");
        std::fs::write(&claim, "{}\n").unwrap();
        let fp = claim_fingerprint(&claim).unwrap();
        assert!(claim_unchanged(&claim, &fp));
        std::fs::write(&claim, "{}\n{}\n").unwrap();
        assert!(!claim_unchanged(&claim, &fp), "appended claim must be left for next sweep");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn orphan_claim_dedup_ignores_mutable_fields() {
        // F-12: claim copy (pending/seq=0/attempts=0, no log_index) must
        // match the merged entry even after it was acked (status,
        // log_index, attempts changed), or it is re-queued as a duplicate.
        let dir = temp_data_dir("orphandup");
        let claim = OutboxEntry { seq: 0, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 };
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("outbox-spill.claim.999"), format!("{}\n", serde_json::to_string(&claim).unwrap())).unwrap();
        let merged = OutboxEntry { seq: 7, status: "acked".to_string(), verdict: sample(), log_index: Some(3), attempts: 2 };
        let fresh = orphan_claim_entries(&dir, &[merged], true).unwrap();
        assert!(fresh.is_empty(), "already-merged claim must not re-queue: {fresh:?}");
        // Legitimate duplicate: a second identical verdict not in entries stays.
        let extra = OutboxEntry { seq: 0, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 };
        std::fs::write(dir.join("outbox-spill.claim.1000"), format!("{}\n", serde_json::to_string(&extra).unwrap())).unwrap();
        let fresh = orphan_claim_entries(&dir, &[OutboxEntry { seq: 7, status: "acked".to_string(), verdict: sample(), log_index: Some(3), attempts: 2 }], true).unwrap();
        assert_eq!(fresh.len(), 1, "one unmatched duplicate copy must be recovered");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn flush_stops_after_each_nonquarantined_failure_kind() {
        // F-8 (round-2): reviewer-mismatch / decode / delivery all stop
        // flush until quarantined, preserving seq order.
        assert!(flush_should_stop(false));
        assert!(!flush_should_stop(true));
        let dir = temp_data_dir("fence");
        let _held = WriteFence::acquire(&dir).unwrap();
        let t = std::time::Instant::now();
        assert!(WriteFence::acquire_with_timeout(&dir, std::time::Duration::from_millis(100)).is_err());
        assert!(t.elapsed() < std::time::Duration::from_secs(5), "fence wait is bounded short");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn delivery_errors_burn_attempts_and_quarantine() {
        // F-52: delivery errors are Counted (never Permanent from untrusted
        // text, F-7) — a persistent rejection (e.g. never allowlisted)
        // burns one attempt per flush and quarantines at the cap instead
        // of stalling the head of the queue forever; `reset` recovers it.
        for msg in [
            "attest: reviewer is not on the allowlist",
            "attest: caller is not the reviewer principal",
            "attest: reviewer quota exceeded (10000 entries)",
            "attest: global attestation cap reached",
            "attest: invalid input: x",
            "replica error page: attest: reviewer quota exceeded",
        ] {
            assert_eq!(classify_delivery_error(msg), FailureKind::Counted, "{msg}");
        }
        // F-45/F-68: structured canister rejections — transient states
        // (delisted, inconclusive reconcile) never burn attempts;
        // quota/global-cap are terminal/monotonic, so Counted (burn
        // attempts, quarantine at cap, resettable); only
        // submission-intrinsic ones are Permanent.
        assert_eq!(classify_attest_error(&AttestError::NotAllowlisted), FailureKind::Counted, "F-81: delisted burns/quarantines via reset, never wedges head forever");
        assert_eq!(classify_attest_error(&AttestError::QuotaExceeded), FailureKind::Counted);
        assert_eq!(classify_attest_error(&AttestError::GlobalCapExceeded), FailureKind::Counted);
        assert_eq!(classify_attest_error(&AttestError::Transient("x".into())), FailureKind::Transient);
        assert_eq!(classify_attest_error(&AttestError::InvalidInput("x".into())), FailureKind::Permanent);
        assert_eq!(classify_attest_error(&AttestError::CallerMismatch), FailureKind::Permanent);
        let mut blocked = OutboxEntry { seq: 0, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 };
        let kind = classify_delivery_error("attest: reviewer is not on the allowlist");
        assert!(!record_delivery_failure(&mut blocked, kind));
        assert!(!record_delivery_failure(&mut blocked, kind));
        assert!(record_delivery_failure(&mut blocked, kind), "quarantined at cap, later seqs unblocked");
        assert_eq!((blocked.attempts, blocked.status.as_str()), (MAX_DELIVERY_ATTEMPTS, "quarantined"));
        assert!(reset_entry(&mut blocked));
        assert_eq!((blocked.attempts, blocked.status.as_str()), (0, "pending"));
        // F-34: recovered spill/claim entries are forced pending.
        let mut recovered = OutboxEntry { seq: 9, status: "acked".to_string(), verdict: sample(), log_index: Some(3), attempts: 2 };
        force_pending(&mut recovered);
        assert_eq!(recovered.status, "pending");
        assert_eq!(recovered.log_index, None);
        assert_eq!(recovered.attempts, 0);
        let mut e = OutboxEntry { seq: 0, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 };
        for _ in 0..5 {
            assert!(!record_delivery_failure(&mut e, FailureKind::Transient));
        }
        assert_eq!(e.status, "pending");
        assert_eq!(e.attempts, 0);
        // F-30: counted poison failures burn attempts and quarantine at the cap.
        let mut p = OutboxEntry { seq: 1, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 };
        assert!(!record_delivery_failure(&mut p, FailureKind::Counted));
        assert_eq!((p.attempts, p.status.as_str()), (1, "pending"));
        assert!(!record_delivery_failure(&mut p, FailureKind::Counted));
        assert!(record_delivery_failure(&mut p, FailureKind::Counted));
        assert_eq!((p.attempts, p.status.as_str()), (MAX_DELIVERY_ATTEMPTS, "quarantined"));
        assert!(record_delivery_failure(&mut e, FailureKind::Permanent));
        assert_eq!(e.status, "quarantined");
        assert!(reset_entry(&mut e));
        assert_eq!(e.status, "pending");
        assert_eq!(e.attempts, 0);
    }

    #[test]
    fn write_entries_failure_leaves_no_tmp() {
        // F-19: a fenced-out write must not leak outbox.jsonl.tmp.*.
        let dir = temp_data_dir("tmpfail");
        let lock = acquire_lock(&dir).unwrap();
        std::fs::write(dir.join("outbox.lock"), "successor-token").unwrap();
        assert!(write_entries(&dir, &[], &lock).is_err());
        let leaked: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| {
                e.file_name()
                    .to_str()
                    .map(|n| n.starts_with("outbox.jsonl.tmp."))
                    .unwrap_or(false)
            })
            .collect();
        assert!(leaked.is_empty(), "tmp files leaked: {leaked:?}");
        drop(lock);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn readonly_read_never_quarantines() {
        // F-20: pending-style reads write no *.corrupt.* files, however
        // often repeated; the locked read still quarantines.
        let dir = temp_data_dir("readonly");
        std::fs::create_dir_all(&dir).unwrap();
        let good = OutboxEntry {
            seq: 0,
            status: "pending".to_string(),
            verdict: sample(),
            log_index: None,
            attempts: 0,
        };
        std::fs::write(
            dir.join("outbox.jsonl"),
            format!("{}\nnot-json\n", serde_json::to_string(&good).unwrap()),
        )
        .unwrap();
        for _ in 0..2 {
            let entries = read_entries_readonly(&dir).unwrap();
            assert_eq!(entries.len(), 1);
        }
        let corrupt: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| {
                e.file_name()
                    .to_str()
                    .map(|n| n.contains(".corrupt."))
                    .unwrap_or(false)
            })
            .collect();
        assert!(corrupt.is_empty(), "readonly read quarantined: {corrupt:?}");
        assert_eq!(read_entries(&dir).unwrap().len(), 1);
        let corrupt: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| {
                e.file_name()
                    .to_str()
                    .map(|n| n.contains(".corrupt."))
                    .unwrap_or(false)
            })
            .collect();
        assert_eq!(corrupt.len(), 1, "locked read must quarantine once");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn assert_held_fails_after_lease_reclaimed() {
        let dir = temp_data_dir("reclaimed");
        let lock = acquire_lock(&dir).unwrap();
        std::fs::write(dir.join("outbox.lock"), "successor-token").unwrap();
        assert!(lock.assert_held().is_err(), "stale holder must be fenced out");
        drop(lock);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn chain_snapshot_decodes_the_two_value_reply() {
        // `chain_snapshot : () -> (nat64, text)` in forge-attestation.did.
        let reply = Encode!(&3u64, &"ab").unwrap();
        assert_eq!(decode_chain_snapshot(&reply).unwrap(), (3, "ab".to_string()));
    }

    #[test]
    fn fetch_end_root_missing_record_fails_closed() {
        // F-48: missing/corrupt intermediate tip entry is Err, never Ok("").
        assert!(end_root_or_bail(None, 5).is_err());
        let mut rec = Attestation {
            log_index: 4,
            repo: "r".into(),
            pr: 1,
            commit_sha: "a".repeat(40),
            reviewer_principal: sample().reviewer_principal,
            score: "2/5".into(),
            verdict: "pass".into(),
            findings_hash: "a".repeat(64),
            ci_run_id: "1".into(),
            timestamp: 0,
            attested_by: sample().reviewer_principal,
            prev_hash: "0".repeat(64),
            entry_hash: "f".repeat(64),
        };
        assert_eq!(end_root_or_bail(Some(rec.clone()), 5).unwrap(), "f".repeat(64));
        rec.log_index = 9;
        assert!(end_root_or_bail(Some(rec), 5).is_err(), "wrong index must fail closed");
    }

    #[test]
    fn chain_walk_outcome_requires_stable_snapshot() {
        // F-36: only a stable snapshot yields a verdict; a pass or fail
        // against a snapshot that kept changing is inconclusive (retry),
        // never a false verify result.
        assert_eq!(chain_walk_outcome(true, true), ChainWalkOutcome::Verified);
        assert_eq!(chain_walk_outcome(false, true), ChainWalkOutcome::Rejected);
        assert_eq!(chain_walk_outcome(true, false), ChainWalkOutcome::Retry);
        assert_eq!(chain_walk_outcome(false, false), ChainWalkOutcome::Retry);
        // F-15: intermediate-window failures are inconclusive, not rejected.
        assert_eq!(window_outcome(true, false, true), ChainWalkOutcome::Verified);
        assert_eq!(window_outcome(false, false, true), ChainWalkOutcome::Retry);
        assert_eq!(window_outcome(false, true, true), ChainWalkOutcome::Rejected);
        assert_eq!(window_outcome(false, true, false), ChainWalkOutcome::Retry);
        // F-31: saturating window end near u64::MAX (no wrap/panic).
        assert_eq!(window_end(u64::MAX, u64::MAX), u64::MAX);
        assert_eq!(window_end(u64::MAX - 50, u64::MAX), u64::MAX);
        assert_eq!(window_end(0, 5), 5);
        assert_eq!(window_end(10, 1000), 110);
    }

    #[test]
    fn restore_claim_terminates_both_segments_without_blank_line() {
        // F-20: claim tail and existing tail each get exactly one newline.
        let dir = temp_data_dir("restoreclaim");
        std::fs::create_dir_all(&dir).unwrap();
        let claim = dir.join("outbox-spill.claim.1");
        let spill = spill_path(&dir);
        std::fs::write(&claim, b"claimline").unwrap();
        std::fs::write(&spill, b"existingline").unwrap();
        restore_claim_locked(&claim, &spill).unwrap();
        assert_eq!(std::fs::read(&spill).unwrap(), b"claimline\nexistingline\n");
        assert!(!claim.exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn spill_lock_busy_falls_back_to_shard() {
        // F-34: with the spill lock held past its deadline, submit must
        // queue locally (claim shard) instead of exiting non-zero; the
        // next merge sweep recovers the shard entry.
        let dir = temp_data_dir("spillbusy");
        let held = acquire_spill_lock(&dir).unwrap();
        let entry = OutboxEntry { seq: 0, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 };
        append_spill_entry(&dir, &entry).unwrap();
        assert!(!orphan_claim_files(&dir).is_empty(), "fallback shard must exist");
        drop(held);
        let lock = acquire_lock(&dir).unwrap();
        let mut entries = Vec::new();
        merge_spill(&dir, &mut entries, &lock).unwrap();
        assert_eq!(entries.len(), 1);
        assert!(orphan_claim_files(&dir).is_empty());
        drop(lock);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn symlinked_spill_is_refused_and_target_untouched() {
        // F-28: a pre-planted spill symlink must fail closed (O_NOFOLLOW);
        // the append and chmod 0600 must not reach its target.
        use std::os::unix::fs::PermissionsExt;
        let dir = temp_data_dir("spilllink");
        std::fs::create_dir_all(&dir).unwrap();
        let outside = dir.join("outside-target.txt");
        std::fs::write(&outside, b"keep-me").unwrap();
        std::fs::set_permissions(&outside, std::fs::Permissions::from_mode(0o644)).unwrap();
        std::os::unix::fs::symlink(&outside, spill_path(&dir)).unwrap();
        let entry = OutboxEntry { seq: 0, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 };
        assert!(append_spill_entry(&dir, &entry).is_err(), "symlinked spill must be refused");
        assert_eq!(std::fs::read(&outside).unwrap(), b"keep-me", "target must not be appended to");
        assert_eq!(std::fs::metadata(&outside).unwrap().permissions().mode() & 0o777, 0o644, "target must not be chmodded");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn tmp_create_new_nofollow_refuses_symlink() {
        // F-60: pre-planted symlink at the tmp path must fail closed;
        // its target is neither written nor chmodded.
        use std::os::unix::fs::PermissionsExt;
        let dir = temp_data_dir("tmplink");
        std::fs::create_dir_all(&dir).unwrap();
        let outside = dir.join("outside.txt");
        std::fs::write(&outside, b"keep-me").unwrap();
        std::fs::set_permissions(&outside, std::fs::Permissions::from_mode(0o644)).unwrap();
        let tmp = dir.join("outbox.jsonl.tmp.planted");
        std::os::unix::fs::symlink(&outside, &tmp).unwrap();
        assert!(create_private_new_nofollow(&tmp).is_err(), "F-60: symlinked tmp must be refused (O_EXCL|O_NOFOLLOW)");
        assert_eq!(std::fs::read(&outside).unwrap(), b"keep-me");
        assert_eq!(std::fs::metadata(&outside).unwrap().permissions().mode() & 0o777, 0o644);
        // Existing regular file is likewise refused; fresh path is 0600-capable.
        assert!(create_private_new_nofollow(&outside).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn private_files_and_unpredictable_tokens() {
        // F-21: lock/outbox/spill/quarantine files are 0600 and lock
        // tokens carry an unpredictable random suffix.
        use std::os::unix::fs::PermissionsExt;
        let t1 = lock_token();
        let t2 = lock_token();
        assert_ne!(t1, t2);
        assert_eq!(t1.rsplit('-').next().unwrap().len(), 16, "random suffix: {t1}");
        let dir = temp_data_dir("priv");
        let lock = acquire_lock(&dir).unwrap();
        let entries = vec![OutboxEntry { seq: 0, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 }];
        write_entries(&dir, &entries, &lock).unwrap();
        let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode(&dir.join("outbox.jsonl")), 0o600);
        assert_eq!(mode(&dir.join("outbox.lock")), 0o600);
        append_spill_entry(&dir, &entries[0]).unwrap();
        assert_eq!(mode(&spill_path(&dir)), 0o600);
        quarantine(&dir, "outbox.jsonl", &["bad"]).unwrap();
        let q: Vec<_> = std::fs::read_dir(&dir).unwrap().filter_map(|e| e.ok()).map(|e| e.path())
            .filter(|p| p.to_string_lossy().contains(".corrupt.")).collect();
        assert_eq!(q.len(), 1);
        assert_eq!(mode(&q[0]), 0o600);
        drop(lock);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn orphan_claims_order_by_counter_not_random_suffix() {
        // F-52: same-nanos shards order by counter (3rd token field),
        // not by pid or the trailing random hex suffix.
        let dir = temp_data_dir("claimorder");
        std::fs::create_dir_all(&dir).unwrap();
        for name in [
            "outbox-spill.claim.999-1000-10-0000000000000000",
            "outbox-spill.claim.111-1000-2-ffffffffffffffff",
            "outbox-spill.claim.555-999-99-aaaaaaaaaaaaaaaa",
        ] {
            std::fs::write(dir.join(name), b"").unwrap();
        }
        let order: Vec<String> = orphan_claim_files(&dir)
            .iter()
            .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
            .collect();
        assert_eq!(
            order,
            vec![
                "outbox-spill.claim.555-999-99-aaaaaaaaaaaaaaaa",
                "outbox-spill.claim.111-1000-2-ffffffffffffffff",
                "outbox-spill.claim.999-1000-10-0000000000000000",
            ]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn restore_claim_propagates_existing_read_error() {
        // A spill that cannot be read (here: a directory) must error and
        // leave the claim intact, never be treated as empty and renamed over.
        let dir = temp_data_dir("restoreclaimerr");
        std::fs::create_dir_all(&dir).unwrap();
        let claim = dir.join("outbox-spill.claim.1");
        let spill = spill_path(&dir);
        std::fs::write(&claim, b"claimline").unwrap();
        std::fs::create_dir(&spill).unwrap();
        assert!(restore_claim_locked(&claim, &spill).is_err());
        assert!(claim.exists());
        assert!(spill.is_dir());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn stranded_complete_staging_recovered_incomplete_left() {
        // F-8 (round-2): crash between staging sync and rename must not
        // strand the entry; an unterminated staging file is in-flight.
        let dir = temp_data_dir("stagingrecover");
        std::fs::create_dir_all(&dir).unwrap();
        let entry = OutboxEntry { seq: 0, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 };
        let line = format!("{}\n", serde_json::to_string(&entry).unwrap());
        std::fs::write(dir.join("outbox-spill.staging.999"), &line).unwrap();
        std::fs::write(dir.join("outbox-spill.staging.1000"), "{}").unwrap();
        assert_eq!(orphan_claim_entries(&dir, &[], false).unwrap().len(), 1, "pending must count stranded staging");
        let lock = acquire_lock(&dir).unwrap();
        let mut entries = Vec::new();
        merge_spill(&dir, &mut entries, &lock).unwrap();
        assert_eq!(entries.len(), 1);
        assert!(!dir.join("outbox-spill.staging.999").exists(), "folded staging must be consumed");
        assert!(dir.join("outbox-spill.staging.1000").exists(), "incomplete staging must be left alone");
        drop(lock);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn merge_error_persists_entries_stripping_quarantined_lines() {
        // F-10 (round-2): submit/reset path must persist parsed entries
        // on merge error so quarantined lines are stripped once.
        let dir = temp_data_dir("mergepersist");
        std::fs::create_dir_all(&dir).unwrap();
        let good = OutboxEntry { seq: 0, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 };
        let good_line = serde_json::to_string(&good).unwrap();
        std::fs::write(dir.join("outbox.jsonl"), format!("{good_line}\nnot-json\n")).unwrap();
        std::fs::create_dir(dir.join("outbox-spill.claim.999")).unwrap();
        let lock = acquire_lock(&dir).unwrap();
        for _ in 0..2 {
            let mut entries = read_entries(&dir).unwrap();
            assert!(merge_spill_persisting_on_error(&dir, &mut entries, &lock).is_err());
        }
        let corrupt: Vec<_> = std::fs::read_dir(&dir).unwrap().filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_str().map(|n| n.contains(".corrupt.")).unwrap_or(false)).collect();
        assert_eq!(corrupt.len(), 1, "quarantined lines must be stripped once: {corrupt:?}");
        assert_eq!(std::fs::read_to_string(dir.join("outbox.jsonl")).unwrap(), format!("{good_line}\n"));
        drop(lock);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn opt_arg_valueless_flag_errors_not_absent() {
        let v = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert!(opt_arg(&v(&["reset", "--seq"]), "--seq").is_err(), "F-20 trailing --seq must error, not reset-all");
        assert!(opt_arg(&v(&["verify", "--file"]), "--file").is_err(), "F-21 trailing --file must error, not bounded-only");
        assert_eq!(opt_arg(&v(&["--seq", "7"]), "--seq").unwrap(), Some("7".to_string()));
        assert_eq!(opt_arg(&v(&["--data-dir", "x"]), "--seq").unwrap(), None);
    }

    #[test]
    fn crash_aliased_claim_and_spill_merge_once() {
        // F-22: crash left claim+spill naming same verdicts; merge adds them once.
        let dir = temp_data_dir("aliasclaim");
        std::fs::create_dir_all(&dir).unwrap();
        let entry = OutboxEntry { seq: 0, status: "pending".to_string(), verdict: sample(), log_index: None, attempts: 0 };
        let line = format!("{}\n", serde_json::to_string(&entry).unwrap());
        std::fs::write(spill_path(&dir), &line).unwrap();
        std::fs::hard_link(spill_path(&dir), dir.join("outbox-spill.claim.999-1000-0-0000000000000000")).unwrap();
        let lock = acquire_lock(&dir).unwrap();
        let mut entries = Vec::new();
        merge_spill(&dir, &mut entries, &lock).unwrap();
        assert_eq!(entries.len(), 1, "aliased claim+spill must not duplicate");
        drop(lock);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn identity_file_must_be_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let dir = temp_data_dir("identityperm");
        std::fs::create_dir_all(&dir).unwrap();
        let pem = dir.join("identity.pem");
        std::fs::write(&pem, b"pem").unwrap();
        for bad in [0o644, 0o640, 0o604] {
            std::fs::set_permissions(&pem, std::fs::Permissions::from_mode(bad)).unwrap();
            assert!(check_identity_owner_only(&pem).is_err(), "mode {bad:o} must be rejected");
        }
        for good in [0o600, 0o400] {
            std::fs::set_permissions(&pem, std::fs::Permissions::from_mode(good)).unwrap();
            assert!(check_identity_owner_only(&pem).is_ok(), "mode {good:o} must be accepted");
        }
        assert!(check_identity_owner_only(&dir.join("missing.pem")).is_err());
        // F-31: symlink to an owner-only file is refused (O_NOFOLLOW).
        let link = dir.join("link.pem");
        std::os::unix::fs::symlink(&pem, &link).unwrap();
        assert!(check_identity_owner_only(&link).is_err(), "symlink identity must be rejected");
        // F-21: a second hard link to the same owner-only inode (e.g. at
        // a group-readable path) must be rejected despite the 0600 mode.
        std::fs::set_permissions(&pem, std::fs::Permissions::from_mode(0o600)).unwrap();
        let alias = dir.join("alias.pem");
        std::fs::hard_link(&pem, &alias).unwrap();
        assert!(check_identity_owner_only(&pem).is_err(), "hardlinked identity must be rejected");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
