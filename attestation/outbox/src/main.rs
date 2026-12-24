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
//!       --canister <canister-id> --identity <identity.pem>
//!   forge-attestation-outbox verify --url <replica-url> --canister <id> \
//!       --identity <identity.pem> --index <n> --findings-hash <hex>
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
    match Principal::from_text(&input.reviewer_principal) {
        Ok(p) if p != Principal::anonymous() => {}
        _ => {
            return Err(
                "reviewer_principal must be a valid non-anonymous principal".to_string(),
            )
        }
    }
    check_field("score", &input.score, 16)?;
    check_field("verdict", &input.verdict, 32)?;
    check_field("ci_run_id", &input.ci_run_id, 128)?;
    if !is_hex_of_len(&input.commit_sha, &[40, 64]) {
        return Err("commit_sha must be 40 or 64 hex chars".to_string());
    }
    if !is_hex_of_len(&input.findings_hash, &[64]) {
        return Err("findings_hash must be 64 hex chars".to_string());
    }
    Ok(())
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

#[derive(Serialize, Deserialize, Clone, Debug)]
struct OutboxEntry {
    seq: u64,
    status: String, // "pending" | "acked"
    verdict: AttestationInput,
    #[serde(default)]
    log_index: Option<u64>,
}

fn outbox_path(data_dir: &Path) -> PathBuf {
    data_dir.join("outbox.jsonl")
}

fn read_entries(data_dir: &Path) -> Result<Vec<OutboxEntry>> {
    let path = outbox_path(data_dir);
    if !path.exists() {
        return Ok(Vec::new());
    }
    let text = std::fs::read_to_string(&path)?;
    let mut out = Vec::new();
    for line in text.lines() {
        if line.trim().is_empty() {
            continue;
        }
        out.push(serde_json::from_str(line)?);
    }
    Ok(out)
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
        use std::os::unix::fs::MetadataExt;
        let content = std::fs::read_to_string(&self.path)
            .with_context(|| format!("outbox lock {} lost", self.path.display()))?;
        if content.trim() != self.token {
            anyhow::bail!("outbox lock {} lost to another holder", self.path.display());
        }
        let path_meta = std::fs::metadata(&self.path)?;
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
                let _ = std::fs::hard_link(&trash, &self.path);
            }
            let _ = std::fs::remove_file(&trash);
        }
    }
}

fn lock_token() -> String {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!(
        "{}-{nanos}-{}",
        std::process::id(),
        COUNTER.fetch_add(1, Ordering::SeqCst)
    )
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
            let ours = {
                let f = file.lock().unwrap();
                let own = f.metadata();
                match (own, std::fs::metadata(&path), std::fs::read_to_string(&path)) {
                    (Ok(own), Ok(pm), Ok(c)) => {
                        c.trim() == token && (pm.dev(), pm.ino()) == (own.dev(), own.ino())
                    }
                    _ => false,
                }
            };
            if !ours {
                return;
            }
            if let Ok(mut f) = file.lock() {
                let _ = f.seek(std::io::SeekFrom::Start(0));
                let _ = f.write_all(token.as_bytes());
            }
        }
    })
}

fn acquire_lock(data_dir: &Path) -> Result<OutboxLock> {
    use std::os::unix::fs::MetadataExt;
    std::fs::create_dir_all(data_dir)?;
    let path = data_dir.join("outbox.lock");
    // Queue indefinitely for the lock: flush may hold it across network
    // delivery for >60s, and submit must queue behind it (local write only,
    // no network) instead of failing and losing the verdict.
    loop {
        match std::fs::OpenOptions::new().write(true).create_new(true).open(&path) {
            Ok(f) => {
                let token = lock_token();
                let file = Arc::new(std::sync::Mutex::new(f));
                file.lock().unwrap().write_all(token.as_bytes())?;
                let stop = Arc::new(AtomicBool::new(false));
                let heartbeat =
                    spawn_heartbeat(file.clone(), path.clone(), token.clone(), stop.clone());
                return Ok(OutboxLock {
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
                                                .and_then(|t| t.elapsed())
                                                .map(|d| d.as_secs() > 60)
                                                .unwrap_or(false)
                                    })
                                    .unwrap_or(false);
                            if same {
                                let _ = std::fs::remove_file(&stale_path);
                            } else {
                                let _ = std::fs::hard_link(&stale_path, &path);
                                let _ = std::fs::remove_file(&stale_path);
                            }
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

fn write_entries(data_dir: &Path, entries: &[OutboxEntry]) -> Result<()> {
    std::fs::create_dir_all(data_dir)?;
    let tmp = data_dir.join(format!("outbox.jsonl.tmp.{}", std::process::id()));
    let mut text = String::new();
    for e in entries {
        text.push_str(&serde_json::to_string(e)?);
        text.push('\n');
    }
    {
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(&tmp)?;
        f.write_all(text.as_bytes())?;
        f.sync_all()?;
    }
    std::fs::rename(&tmp, outbox_path(data_dir))?;
    // Fsync the parent directory so the rename itself survives power loss.
    std::fs::File::open(data_dir)?.sync_all()?;
    Ok(())
}

fn arg(args: &[String], name: &str) -> Result<String> {
    args.windows(2)
        .find(|w| w[0] == name)
        .map(|w| w[1].clone())
        .with_context(|| format!("missing required argument {name}"))
}

async fn build_agent(url: &str, identity_pem: &Path) -> Result<Agent> {
    let identity = Secp256k1Identity::from_pem_file(identity_pem)
        .with_context(|| format!("load identity from {}", identity_pem.display()))?;
    let agent = Agent::builder()
        .with_url(url)
        .with_identity(identity)
        .build()?;
    if is_local_url(url) {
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
    Some(host.trim_end_matches('.').to_ascii_lowercase())
}

/// Local replica iff the exact decoded host is a loopback alias or a
/// single-label container/intranet hostname — `localhost.evil.example`
/// and percent-encoded lookalikes such as `attacker%2eexample` are not
/// local. Unparseable URLs are not local (fail closed: no root-key fetch).
fn is_local_url(url: &str) -> bool {
    match url_host(url) {
        Some(h) => {
            matches!(h.as_str(), "localhost" | "127.0.0.1" | "::1" | "0.0.0.0")
                || (!h.is_empty() && !h.contains('.') && !h.contains(':'))
        }
        None => false,
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let cmd = args.first().map(|s| s.as_str()).unwrap_or("");
    match cmd {
        "submit" => {
            let data_dir = PathBuf::from(arg(&args, "--data-dir")?);
            let file = arg(&args, "--file")?;
            let verdict: AttestationInput =
                serde_json::from_str(&std::fs::read_to_string(&file)?)
                    .with_context(|| format!("parse verdict file {file}"))?;
            // Reject verdicts the canister would trap on before queueing;
            // otherwise they sit pending forever, failing every flush.
            if let Err(e) = validate_input(&verdict) {
                anyhow::bail!("invalid verdict file {file}: {e}");
            }
            let _lock = acquire_lock(&data_dir)?;
            let mut entries = read_entries(&data_dir)?;
            let seq = entries.iter().map(|e| e.seq).max().map(|m| m + 1).unwrap_or(0);
            entries.push(OutboxEntry {
                seq,
                status: "pending".to_string(),
                verdict,
                log_index: None,
            });
            _lock.assert_held()?;
            write_entries(&data_dir, &entries)?;
            // Fire-and-forget: no network was touched.
            println!("queued seq={seq} (local outbox only; run flush to deliver)");
            Ok(())
        }
        "pending" => {
            let data_dir = PathBuf::from(arg(&args, "--data-dir")?);
            let entries = read_entries(&data_dir)?;
            let pending = entries.iter().filter(|e| e.status == "pending").count();
            println!("entries={} pending={}", entries.len(), pending);
            Ok(())
        }
        "flush" => {
            let data_dir = PathBuf::from(arg(&args, "--data-dir")?);
            let url = arg(&args, "--url")?;
            let canister = Principal::from_text(arg(&args, "--canister")?)?;
            let identity = PathBuf::from(arg(&args, "--identity")?);
            let _lock = acquire_lock(&data_dir)?;
            let mut entries = read_entries(&data_dir)?;
            if !entries.iter().any(|e| e.status == "pending") {
                println!("flush: nothing pending");
                return Ok(());
            }
            let agent = match build_agent(&url, &identity).await {
                Ok(a) => a,
                Err(e) => {
                    // Chain unreachable: degrade, never halt the caller.
                    eprintln!("flush: agent unavailable ({e:#}); entries stay pending");
                    return Ok(());
                }
            };
            let mut delivered = 0usize;
            let mut failed = 0usize;
            // Per-entry failures (encode/decode/delivery) never abort the
            // loop, and each ack is persisted immediately so a crash or a
            // later entry's failure cannot resubmit already-acked entries.
            // The canister also dedups identical resubmissions.
            for idx in 0..entries.len() {
                let (seq, verdict) = (entries[idx].seq, entries[idx].verdict.clone());
                if entries[idx].status != "pending" {
                    continue;
                }
                let encoded = match Encode!(&verdict) {
                    Ok(b) => b,
                    Err(e) => {
                        failed += 1;
                        eprintln!("flush: seq={seq} encode failed ({e}); stays pending");
                        continue;
                    }
                };
                match agent.update(&canister, "attest").with_arg(encoded).call_and_wait().await {
                    Ok(bytes) => match Decode!(bytes.as_slice(), u64) {
                        Ok(log_index) => {
                            entries[idx].status = "acked".to_string();
                            entries[idx].log_index = Some(log_index);
                            delivered += 1;
                            println!("flush: seq={seq} acked log_index={log_index}");
                            if let Err(e) = _lock.assert_held().and_then(|()| write_entries(&data_dir, &entries)) {
                                eprintln!("flush: seq={seq} ack persist failed ({e:#}); will retry final write");
                            }
                        }
                        Err(e) => {
                            failed += 1;
                            eprintln!("flush: seq={seq} decode failed ({e}); stays pending");
                        }
                    },
                    Err(e) => {
                        failed += 1;
                        eprintln!("flush: seq={seq} delivery failed ({e}); stays pending");
                    }
                }
            }
            if let Err(e) = write_entries(&data_dir, &entries) {
                eprintln!("flush: final persist failed ({e:#}); acked seqs may resubmit and dedup on-chain");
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
            let agent = build_agent(&url, &identity).await?;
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
                    let bytes = agent
                        .update(&canister, "verify_attestation")
                        .with_arg(Encode!(&index, &findings_hash)?)
                        .call_and_wait()
                        .await?;
                    let ok = Decode!(bytes.as_slice(), bool)?;
                    println!("verify_attestation (certified update call): {ok}");
                    if !ok {
                        std::process::exit(1);
                    }
                    Ok(())
                }
            }
        }
        _ => {
            eprintln!("usage: submit|flush|verify|pending (see file header)");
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
            "http://replica:8000/",
        ] {
            assert!(is_local_url(u), "must be local: {u}");
        }
        for u in [
            "http://localhost.evil.example/",
            "http://attacker%2eexample/",
            "http://attacker%2Eexample:8000/",
            "https://ic0.app/",
            "http://[fd00::1]:8000/",
            "not a url",
        ] {
            assert!(!is_local_url(u), "must not be local: {u}");
        }
        assert_eq!(
            url_host("http://attacker%2eexample:8000/").as_deref(),
            Some("attacker.example")
        );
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
}
