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
use std::path::{Path, PathBuf};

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
/// 60s is treated as stale (holder died) and reclaimed. Removed on drop.
struct OutboxLock {
    path: PathBuf,
}

impl Drop for OutboxLock {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

fn acquire_lock(data_dir: &Path) -> Result<OutboxLock> {
    std::fs::create_dir_all(data_dir)?;
    let path = data_dir.join("outbox.lock");
    for _ in 0..100 {
        match std::fs::OpenOptions::new().write(true).create_new(true).open(&path) {
            Ok(_) => return Ok(OutboxLock { path }),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                if let Ok(m) = std::fs::metadata(&path) {
                    if m.modified().map(|t| t.elapsed().map(|d| d.as_secs() > 60).unwrap_or(false)).unwrap_or(false) {
                        let _ = std::fs::remove_file(&path);
                        continue;
                    }
                }
                std::thread::sleep(std::time::Duration::from_millis(100));
            }
            Err(e) => return Err(e.into()),
        }
    }
    anyhow::bail!("timed out acquiring outbox lock {}", path.display())
}

fn write_entries(data_dir: &Path, entries: &[OutboxEntry]) -> Result<()> {
    std::fs::create_dir_all(data_dir)?;
    let tmp = data_dir.join(format!("outbox.jsonl.tmp.{}", std::process::id()));
    let mut text = String::new();
    for e in entries {
        text.push_str(&serde_json::to_string(e)?);
        text.push('\n');
    }
    std::fs::write(&tmp, text)?;
    std::fs::rename(&tmp, outbox_path(data_dir))?;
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

/// Host part of `url` (lowercased, port/userinfo/brackets stripped), so
/// trust decisions compare the exact host, never a substring.
fn url_host(url: &str) -> Option<String> {
    let after_scheme = url.split_once("://").map(|(_, r)| r).unwrap_or(url);
    let authority = after_scheme.split(['/', '?', '#']).next()?;
    let hostport = authority.rsplit('@').next()?;
    if let Some(rest) = hostport.strip_prefix('[') {
        let end = rest.find(']')?;
        return Some(rest[..end].to_ascii_lowercase());
    }
    let host = hostport.split(':').next()?;
    Some(host.trim_end_matches('.').to_ascii_lowercase())
}

/// Local replica iff the exact host is a loopback alias or a single-label
/// container/intranet hostname — `localhost.evil.example` is not local.
fn is_local_url(url: &str) -> bool {
    match url_host(url) {
        Some(h) => {
            matches!(h.as_str(), "localhost" | "127.0.0.1" | "::1" | "0.0.0.0")
                || (!h.is_empty() && !h.contains('.'))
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
            let _lock = acquire_lock(&data_dir)?;
            let mut entries = read_entries(&data_dir)?;
            let seq = entries.iter().map(|e| e.seq).max().map(|m| m + 1).unwrap_or(0);
            entries.push(OutboxEntry {
                seq,
                status: "pending".to_string(),
                verdict,
                log_index: None,
            });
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
                            if let Err(e) = write_entries(&data_dir, &entries) {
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
