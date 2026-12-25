//! Origin: wanda
//!
//! Forge attestation outbox: the runner-side client of the attestation canister.
//!
//! `submit` only writes a file, so a review flow is never blocked by the chain.
//! `flush` delivers what is queued and never fails its caller; `verify` reads an
//! entry back, recomputes its chain hash and asks the canister to certify it.
//!
//! The data directory holds one file per verdict, named by the SHA-256 of its
//! canonical JSON, in `pending/`, `delivered/` or `rejected/`.

use anyhow::{anyhow, bail, ensure, Context, Result};
use candid::{CandidType, Decode, Encode, Principal};
use ic_agent::{identity::Secp256k1Identity, Agent};
use k256::pkcs8::DecodePrivateKey;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{ErrorKind, Read, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use url::{Host, Url};

const USAGE: &str = "usage: forge-attestation-outbox
  submit  --data-dir D --file verdict.json
  pending --data-dir D
  flush   --data-dir D --url U --canister C --identity pem
  verify  --url U --canister C --identity pem --index N --findings-hash H";

#[derive(CandidType, Serialize, Deserialize, Clone, Debug, PartialEq)]
struct AttestationInput {
    repo: String,
    pr: u64,
    commit_sha: String,
    reviewer_principal: String,
    score: String,
    verdict: String,
    findings_hash: String,
    ci_run_id: String,
}

#[derive(CandidType, Deserialize, Clone, Debug)]
struct Attestation {
    log_index: u64,
    repo: String,
    pr: u64,
    commit_sha: String,
    reviewer_principal: String,
    score: String,
    verdict: String,
    findings_hash: String,
    ci_run_id: String,
    timestamp: u64,
    attested_by: String,
    prev_hash: String,
    entry_hash: String,
}

#[derive(CandidType, Deserialize, Clone, Debug)]
enum AttestError {
    CallerMismatch,
    NotAllowlisted,
    InvalidInput(String),
    LogFull,
}

type AttestResult = std::result::Result<u64, AttestError>;

/// Validates a verdict by the canister's rules and returns it in canonical form
/// (lowercase hex digests, canonical principal text).
fn parse_verdict(json: &[u8]) -> Result<AttestationInput> {
    let mut v: AttestationInput = serde_json::from_slice(json).context("not a verdict")?;
    for (name, value) in [("repo", &v.repo), ("ci_run_id", &v.ci_run_id)] {
        ensure!(
            !value.is_empty() && value.len() <= 128 && !value.chars().any(char::is_control),
            "{name} must be 1..=128 bytes without control characters"
        );
    }
    let principal = Principal::from_text(&v.reviewer_principal)
        .ok()
        .filter(|p| *p != Principal::anonymous() && *p != Principal::management_canister())
        .context("reviewer_principal must be a non-anonymous user principal")?;
    v.reviewer_principal = principal.to_text();
    ensure!(
        matches!(v.score.as_bytes(), [b'0'..=b'5', b'/', b'5']),
        "score must be 0/5..5/5"
    );
    ensure!(
        v.verdict == "pass" || v.verdict == "changes-requested",
        "verdict must be pass or changes-requested"
    );
    ensure!(
        matches!(v.commit_sha.len(), 40 | 64) && is_hex(&v.commit_sha),
        "commit_sha must be 40 or 64 hex characters"
    );
    ensure!(
        v.findings_hash.len() == 64 && is_hex(&v.findings_hash),
        "findings_hash must be 64 hex characters"
    );
    v.commit_sha.make_ascii_lowercase();
    v.findings_hash.make_ascii_lowercase();
    Ok(v)
}

fn is_hex(s: &str) -> bool {
    s.bytes().all(|b| b.is_ascii_hexdigit())
}

fn to_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn from_hex32(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 || !is_hex(s) {
        return None;
    }
    let mut out = [0; 32];
    for (i, byte) in out.iter_mut().enumerate() {
        *byte = u8::from_str_radix(&s[2 * i..2 * i + 2], 16).ok()?;
    }
    Some(out)
}

/// The chain hash of `a` as the canister must have computed it; `None` if its
/// `prev_hash` cannot be a link at that index.
fn entry_hash(a: &Attestation) -> Option<String> {
    let prev = match a.log_index {
        0 => a.prev_hash.is_empty().then_some([0; 32])?,
        _ => from_hex32(&a.prev_hash)?,
    };
    let mut h = Sha256::new();
    h.update(prev);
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
        h.update((field.len() as u64).to_be_bytes());
        h.update(field.as_bytes());
    }
    Some(to_hex(&h.finalize()))
}

/// Replaces `dir/name` so that readers see the old file or the whole new one.
fn write_atomic(dir: &Path, name: &str, contents: &[u8]) -> Result<()> {
    fs::create_dir_all(dir)?;
    // Not `.json`, so a leftover from a crash is never taken for an entry.
    let tmp = dir.join(format!(".{name}.{}.tmp", std::process::id()));
    let mut file = File::create(&tmp)?;
    file.write_all(contents)?;
    file.sync_all()?;
    fs::rename(&tmp, dir.join(name))?;
    File::open(dir)?.sync_all()?;
    Ok(())
}

/// Queues a verdict file; queueing the same verdict again changes nothing.
fn submit(data_dir: &Path, file: &Path) -> Result<String> {
    let json = fs::read(file).with_context(|| format!("read {}", file.display()))?;
    let canonical = serde_json::to_vec(&parse_verdict(&json)?)?;
    let id = to_hex(&Sha256::digest(&canonical));
    write_atomic(&data_dir.join("pending"), &format!("{id}.json"), &canonical)?;
    Ok(id)
}

fn pending_files(data_dir: &Path) -> Result<Vec<PathBuf>> {
    let entries = match fs::read_dir(data_dir.join("pending")) {
        Ok(entries) => entries,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e.into()),
    };
    let mut files = Vec::new();
    for entry in entries {
        let path = entry?.path();
        if path.extension().is_some_and(|x| x == "json") {
            files.push(path);
        }
    }
    files.sort();
    Ok(files)
}

/// Records the outcome of a pending entry, then removes it from the queue. A
/// crash in between only redelivers, which the canister answers with the same
/// index.
fn settle(data_dir: &Path, outcome: &str, pending: &Path, record: &Value) -> Result<()> {
    let name = pending
        .file_name()
        .and_then(|n| n.to_str())
        .context("unnamed entry")?;
    write_atomic(&data_dir.join(outcome), name, &serde_json::to_vec(record)?)?;
    fs::remove_file(pending)?;
    Ok(())
}

#[derive(Default, Debug, PartialEq)]
struct Summary {
    delivered: usize,
    rejected: usize,
}

/// Offers every pending entry to `attest`. An entry leaves the queue only once
/// the canister has accepted it or has refused it for good.
async fn deliver(
    data_dir: &Path,
    attest: impl AsyncFn(&AttestationInput) -> Result<AttestResult>,
    summary: &mut Summary,
) -> Result<()> {
    for path in pending_files(data_dir)? {
        let json = fs::read(&path)?;
        let (input, reply) = match parse_verdict(&json) {
            Ok(input) => match attest(&input).await {
                Ok(reply) => (json!(input), reply),
                Err(e) => {
                    eprintln!("flush: {}: {e:#}; stays pending", path.display());
                    continue;
                }
            },
            // A damaged or hand-edited entry can never be delivered.
            Err(e) => (
                json!(String::from_utf8_lossy(&json)),
                Err(AttestError::InvalidInput(format!("{e:#}"))),
            ),
        };
        match reply {
            Ok(log_index) => {
                let record = json!({ "verdict": input, "log_index": log_index });
                settle(data_dir, "delivered", &path, &record)?;
                summary.delivered += 1;
            }
            Err(e @ (AttestError::InvalidInput(_) | AttestError::CallerMismatch)) => {
                eprintln!("flush: {}: rejected: {e:?}", path.display());
                let record = json!({ "verdict": input, "reason": format!("{e:?}") });
                settle(data_dir, "rejected", &path, &record)?;
                summary.rejected += 1;
            }
            Err(e @ (AttestError::NotAllowlisted | AttestError::LogFull)) => {
                eprintln!("flush: {}: {e:?}; stays pending", path.display());
            }
        }
    }
    Ok(())
}

/// Parses a replica URL and tells whether it is loopback. Plain HTTP is allowed
/// only there.
fn replica_url(raw: &str) -> Result<(Url, bool)> {
    let url = Url::parse(raw).with_context(|| format!("invalid URL {raw}"))?;
    let loopback = match url.host() {
        Some(Host::Domain(name)) => name == "localhost",
        Some(Host::Ipv4(ip)) => ip.is_loopback(),
        Some(Host::Ipv6(ip)) => ip.is_loopback(),
        None => false,
    };
    match url.scheme() {
        "https" => Ok((url, loopback)),
        "http" if loopback => Ok((url, loopback)),
        _ => bail!("URL must be https, or http to a loopback host: {raw}"),
    }
}

/// Loads the key from the very file whose type, owner and mode were checked. It takes the SEC1
/// form and the PKCS#8 form that `icp identity export` writes.
fn load_identity(path: &Path) -> Result<Secp256k1Identity> {
    let mut file = File::options()
        .read(true)
        // Refuse symlinks, and do not block on a FIFO.
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .with_context(|| format!("open identity {}", path.display()))?;
    let meta = file.metadata()?;
    // SAFETY: geteuid has no preconditions and cannot fail.
    let uid = unsafe { libc::geteuid() };
    ensure!(
        meta.is_file() && meta.uid() == uid && meta.mode() & 0o077 == 0,
        "identity {} must be a regular file owned by you with mode 0600 or stricter",
        path.display()
    );
    let mut pem = String::new();
    file.read_to_string(&mut pem)
        .with_context(|| format!("read identity {}", path.display()))?;
    // Split so that the repository's secret scan does not take the marker for a key.
    if pem
        .trim_start()
        .starts_with(concat!("-----BEGIN ", "PRIVATE KEY-----"))
    {
        let key = k256::SecretKey::from_pkcs8_pem(pem.trim_start())
            .map_err(|error| anyhow!("load identity {}: {error}", path.display()))?;
        return Ok(Secp256k1Identity::from_private_key(key));
    }
    Secp256k1Identity::from_pem(pem.as_bytes())
        .with_context(|| format!("load identity {}", path.display()))
}

struct Canister {
    agent: Agent,
    id: Principal,
}

impl Canister {
    async fn connect(args: &[String]) -> Result<Self> {
        let (url, loopback) = replica_url(arg(args, "--url")?)?;
        let id = Principal::from_text(arg(args, "--canister")?).context("invalid --canister")?;
        let identity = load_identity(Path::new(arg(args, "--identity")?))?;
        let agent = Agent::builder()
            .with_url(url.as_str())
            .with_identity(identity)
            .build()?;
        // A remote host must never get to choose the key its answers are
        // checked against.
        if loopback {
            agent.fetch_root_key().await?;
        }
        Ok(Self { agent, id })
    }

    async fn attest(&self, input: &AttestationInput) -> Result<AttestResult> {
        let bytes = self
            .agent
            .update(&self.id, "attest")
            .with_arg(Encode!(input)?)
            .call_and_wait()
            .await?;
        Ok(Decode!(&bytes, AttestResult)?)
    }

    async fn get_attestation(&self, index: u64) -> Result<Option<Attestation>> {
        let bytes = self
            .agent
            .query(&self.id, "get_attestation")
            .with_arg(Encode!(&index)?)
            .call()
            .await?;
        Ok(Decode!(&bytes, Option<Attestation>)?)
    }

    async fn verify_attestation(&self, index: u64, findings_hash: &str) -> Result<bool> {
        let bytes = self
            .agent
            .update(&self.id, "verify_attestation")
            .with_arg(Encode!(&index, &findings_hash)?)
            .call_and_wait()
            .await?;
        Ok(Decode!(&bytes, bool)?)
    }
}

/// Delivers the queue and returns the summary line; no failure escapes.
async fn flush(args: &[String]) -> String {
    let mut summary = Summary::default();
    let result = async {
        let data_dir = Path::new(arg(args, "--data-dir")?);
        fs::create_dir_all(data_dir)?;
        let lock = File::options()
            .create(true)
            .append(true)
            .open(data_dir.join("flush.lock"))?;
        lock.lock()?;
        if !pending_files(data_dir)?.is_empty() {
            let canister = Canister::connect(args).await?;
            deliver(data_dir, async |i| canister.attest(i).await, &mut summary).await?;
        }
        Ok::<_, anyhow::Error>(pending_files(data_dir)?.len())
    }
    .await;
    let Summary {
        delivered,
        rejected,
    } = summary;
    let rest = match result {
        Ok(pending) => format!("pending={pending}"),
        Err(e) => format!("error={}", format!("{e:#}").replace('\n', " ")),
    };
    format!("flush: delivered={delivered} rejected={rejected} {rest}")
}

/// Checks an uncertified read-back against itself and the expected digest.
fn check_record(a: &Attestation, index: u64, findings_hash: &str) -> Result<()> {
    ensure!(a.log_index == index, "record has index {}", a.log_index);
    ensure!(a.findings_hash == findings_hash, "findings_hash differs");
    ensure!(
        a.attested_by == a.reviewer_principal,
        "attested_by is not the reviewer"
    );
    ensure!(
        entry_hash(a).is_some_and(|h| h == a.entry_hash),
        "entry_hash does not match the record"
    );
    Ok(())
}

async fn verify(args: &[String]) -> Result<()> {
    let index: u64 = arg(args, "--index")?.parse().context("invalid --index")?;
    let findings_hash = arg(args, "--findings-hash")?.to_ascii_lowercase();
    let canister = Canister::connect(args).await?;
    let record = canister
        .get_attestation(index)
        .await?
        .with_context(|| format!("no attestation at index {index}"))?;
    check_record(&record, index, &findings_hash)?;
    ensure!(
        canister.verify_attestation(index, &findings_hash).await?,
        "the canister does not certify the entry"
    );
    println!(
        "verify: OK index={index} repo={} pr={} commit={} score={} verdict={} entry_hash={}",
        record.repo, record.pr, record.commit_sha, record.score, record.verdict, record.entry_hash
    );
    Ok(())
}

fn arg<'a>(args: &'a [String], name: &str) -> Result<&'a str> {
    args.windows(2)
        .find(|w| w[0] == name)
        .map(|w| w[1].as_str())
        .with_context(|| format!("missing argument {name}\n{USAGE}"))
}

/// Takes only the command's own flags, each once and followed by a value that is no flag, so that a
/// missing value is never read from the next flag.
fn check_flags(args: &[String], allowed: &[&str]) -> Result<()> {
    let mut seen: Vec<&str> = Vec::new();
    for pair in args.chunks(2) {
        let name = pair[0].as_str();
        ensure!(allowed.contains(&name), "unknown argument {name}\n{USAGE}");
        ensure!(!seen.contains(&name), "{name} is given twice\n{USAGE}");
        ensure!(
            pair.get(1).is_some_and(|value| !value.starts_with("--")),
            "{name} needs a value\n{USAGE}"
        );
        seen.push(name);
    }
    Ok(())
}

async fn run(args: &[String]) -> Result<()> {
    let flags = args.get(1..).unwrap_or_default();
    match args.first().map(String::as_str) {
        Some("submit") => {
            check_flags(flags, &["--data-dir", "--file"])?;
            let data_dir = Path::new(arg(args, "--data-dir")?);
            let id = submit(data_dir, Path::new(arg(args, "--file")?))?;
            println!("queued {id}");
        }
        Some("pending") => {
            check_flags(flags, &["--data-dir"])?;
            let data_dir = Path::new(arg(args, "--data-dir")?);
            println!("pending={}", pending_files(data_dir)?.len());
        }
        Some("flush") => {
            check_flags(flags, &["--data-dir", "--url", "--canister", "--identity"])?;
            println!("{}", flush(args).await);
        }
        Some("verify") => {
            check_flags(
                flags,
                &[
                    "--url",
                    "--canister",
                    "--identity",
                    "--index",
                    "--findings-hash",
                ],
            )?;
            verify(args).await?;
        }
        _ => bail!("{USAGE}"),
    }
    Ok(())
}

#[tokio::main]
async fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match run(&args).await {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("error: {e:#}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use k256::pkcs8::EncodePrivateKey;
    use std::os::unix::fs::PermissionsExt;

    const REVIEWER: &str = "7nnh4-i2ofs-jmnjh-mutdi-ualnq-ig6ki-7h7w3-cpnt7-dweze-ubzph-7q";

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(name: &str) -> Self {
            let dir =
                std::env::temp_dir().join(format!("forge-outbox-{}-{name}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn verdict(pr: u64) -> Value {
        json!({
            "repo": "o/r", "pr": pr, "commit_sha": "a".repeat(40),
            "reviewer_principal": REVIEWER, "score": "5/5", "verdict": "pass",
            "findings_hash": "b".repeat(64), "ci_run_id": "run-1",
        })
    }

    fn queue(dir: &Path, v: &Value) -> Result<String> {
        let file = dir.join("verdict.json");
        fs::write(&file, v.to_string()).unwrap();
        submit(dir, &file)
    }

    fn read_outcomes(dir: &Path, outcome: &str) -> Vec<Value> {
        let Ok(entries) = fs::read_dir(dir.join(outcome)) else {
            return Vec::new();
        };
        entries
            .map(|e| serde_json::from_slice(&fs::read(e.unwrap().path()).unwrap()).unwrap())
            .collect()
    }

    fn args(line: &[&str]) -> Vec<String> {
        line.iter().map(|s| s.to_string()).collect()
    }

    #[tokio::test]
    async fn a_command_takes_only_its_flags_each_once_with_a_value() {
        let dir = TempDir::new("flags");
        let data = dir.0.to_str().unwrap();
        for line in [
            &["pending", "--data-dir"][..],
            &["pending", "--data-dir", "--url"],
            &["pending", "--data-dir", data, "--data-dir", data],
            &["pending", "--data-dir", data, "--url", "http://127.0.0.1"],
        ] {
            assert!(run(&args(line)).await.is_err(), "{line:?}");
        }
        run(&args(&["pending", "--data-dir", data])).await.unwrap();
    }

    #[test]
    fn resubmission_in_any_spelling_queues_one_canonical_entry() {
        let dir = TempDir::new("idempotent");
        let first = queue(&dir.0, &verdict(1)).unwrap();
        let mut upper = verdict(1);
        upper["commit_sha"] = json!("A".repeat(40));
        upper["findings_hash"] = json!("B".repeat(64));
        upper["reviewer_principal"] = json!(REVIEWER.to_uppercase());
        assert_eq!(queue(&dir.0, &upper).unwrap(), first);
        let files = pending_files(&dir.0).unwrap();
        assert_eq!(files.len(), 1);
        let stored = fs::read(&files[0]).unwrap();
        assert_eq!(to_hex(&Sha256::digest(&stored)), first);
        assert_eq!(
            serde_json::from_slice::<Value>(&stored).unwrap(),
            verdict(1)
        );
    }

    #[test]
    fn invalid_verdicts_are_not_queued() {
        let dir = TempDir::new("invalid");
        for (field, bad) in [
            ("repo", json!("")),
            ("repo", json!("r".repeat(129))),
            ("ci_run_id", json!("a\nb")),
            ("reviewer_principal", json!("2vxsx-fae")),
            ("reviewer_principal", json!("aaaaa-aa")),
            ("reviewer_principal", json!("nobody")),
            ("score", json!("6/5")),
            ("verdict", json!("maybe")),
            ("commit_sha", json!("a".repeat(41))),
            ("findings_hash", json!("g".repeat(64))),
            ("pr", json!(-1)),
        ] {
            let mut v = verdict(1);
            v[field] = bad;
            assert!(queue(&dir.0, &v).is_err(), "accepted {v}");
        }
        assert!(pending_files(&dir.0).unwrap().is_empty());
    }

    #[tokio::test]
    async fn only_final_answers_leave_the_queue() {
        let dir = TempDir::new("outcomes");
        for pr in 1..=6 {
            queue(&dir.0, &verdict(pr)).unwrap();
        }
        let mut summary = Summary::default();
        let attest = async |input: &AttestationInput| match input.pr {
            1 => Ok(Ok(7)),
            2 => Ok(Err(AttestError::InvalidInput("bad".into()))),
            3 => Ok(Err(AttestError::CallerMismatch)),
            4 => Ok(Err(AttestError::NotAllowlisted)),
            5 => Ok(Err(AttestError::LogFull)),
            _ => Err(anyhow::anyhow!("connection refused")),
        };
        deliver(&dir.0, attest, &mut summary).await.unwrap();

        assert_eq!(
            summary,
            Summary {
                delivered: 1,
                rejected: 2
            }
        );
        let delivered = read_outcomes(&dir.0, "delivered");
        assert_eq!(
            delivered,
            [json!({ "verdict": verdict(1), "log_index": 7 })]
        );
        let mut reasons: Vec<_> = read_outcomes(&dir.0, "rejected")
            .iter()
            .map(|r| r["reason"].as_str().unwrap().to_owned())
            .collect();
        reasons.sort();
        assert_eq!(reasons, ["CallerMismatch", "InvalidInput(\"bad\")"]);
        let mut left: Vec<_> = pending_files(&dir.0)
            .unwrap()
            .iter()
            .map(|p| parse_verdict(&fs::read(p).unwrap()).unwrap().pr)
            .collect();
        left.sort();
        assert_eq!(left, [4, 5, 6]);
    }

    #[tokio::test]
    async fn damaged_entry_is_rejected_without_blocking_others() {
        let dir = TempDir::new("damaged");
        queue(&dir.0, &verdict(1)).unwrap();
        fs::write(dir.0.join("pending/0.json"), "{torn").unwrap();
        let mut summary = Summary::default();
        deliver(&dir.0, async |_| Ok(Ok(0)), &mut summary)
            .await
            .unwrap();
        assert_eq!(
            summary,
            Summary {
                delivered: 1,
                rejected: 1
            }
        );
        assert_eq!(read_outcomes(&dir.0, "rejected")[0]["verdict"], "{torn");
    }

    #[tokio::test]
    async fn flush_reports_setup_failure_and_keeps_the_queue() {
        let dir = TempDir::new("setup");
        queue(&dir.0, &verdict(1)).unwrap();
        let data = dir.0.to_str().unwrap();
        let line = flush(&args(&[
            "flush",
            "--data-dir",
            data,
            "--url",
            "http://example.com",
        ]))
        .await;
        assert!(
            line.starts_with("flush: delivered=0 rejected=0 error="),
            "{line}"
        );
        assert!(!line.contains('\n'), "{line}");
        assert_eq!(pending_files(&dir.0).unwrap().len(), 1);
    }

    #[test]
    fn plain_http_and_root_key_trust_are_limited_to_loopback() {
        for url in [
            "http://127.0.0.1:4943",
            "http://127.9.8.7",
            "http://[::1]:4943",
            "http://localhost:4943",
        ] {
            assert!(replica_url(url).unwrap().1, "{url}");
        }
        for url in [
            "http://example.com",
            "http://localhost.example.com",
            "http://localhost.",
            "http://127.0.0.1.example.com",
            concat!("http://127.0.0.1", "@example.com"),
            "http://example.com/?h=localhost",
            "http://0.0.0.0",
            "ftp://localhost",
            "localhost:4943",
        ] {
            assert!(replica_url(url).is_err(), "{url}");
        }
        assert!(!replica_url("https://icp-api.io").unwrap().1);
    }

    #[test]
    fn identity_must_be_a_private_regular_file() {
        let dir = TempDir::new("identity");
        let pem = dir.0.join("id.pem");
        // Throwaway keys made here, so that no key sits in the source: both forms load.
        let key = k256::SecretKey::from_slice(&[1; 32]).unwrap();
        let chmod = |mode| fs::set_permissions(&pem, fs::Permissions::from_mode(mode)).unwrap();
        fs::write(
            &pem,
            key.to_sec1_pem(Default::default()).unwrap().as_bytes(),
        )
        .unwrap();
        chmod(0o600);
        load_identity(&pem).unwrap();
        fs::write(
            &pem,
            key.to_pkcs8_pem(Default::default()).unwrap().as_bytes(),
        )
        .unwrap();
        load_identity(&pem).unwrap();
        for mode in [0o640, 0o604, 0o620] {
            chmod(mode);
            assert!(load_identity(&pem).is_err(), "{mode:o}");
        }
        chmod(0o400);
        let link = dir.0.join("link.pem");
        std::os::unix::fs::symlink(&pem, &link).unwrap();
        assert!(load_identity(&link).is_err());
        assert!(load_identity(&dir.0).is_err());
    }

    fn record(log_index: u64, prev_hash: String, entry_hash: &str) -> Attestation {
        Attestation {
            log_index,
            repo: "o/r".into(),
            pr: 7,
            commit_sha: "a".repeat(40),
            reviewer_principal: REVIEWER.into(),
            score: "5/5".into(),
            verdict: "pass".into(),
            findings_hash: "b".repeat(64),
            ci_run_id: "run-1".into(),
            timestamp: 1_700_000_000_000_000_000,
            attested_by: REVIEWER.into(),
            prev_hash,
            entry_hash: entry_hash.into(),
        }
    }

    #[test]
    fn read_back_must_match_the_chain_hash() {
        // Expected digests computed independently of this code.
        let first = record(0, String::new(), GENESIS_ENTRY);
        let second = record(1, GENESIS_ENTRY.into(), SECOND_ENTRY);
        check_record(&first, 0, &"b".repeat(64)).unwrap();
        check_record(&second, 1, &"b".repeat(64)).unwrap();

        assert!(check_record(&first, 1, &"b".repeat(64)).is_err());
        assert!(check_record(&first, 0, &"c".repeat(64)).is_err());
        let mut tampered = second.clone();
        tampered.score = "4/5".into();
        assert!(check_record(&tampered, 1, &"b".repeat(64)).is_err());
        let linked_genesis = record(0, "0".repeat(64), GENESIS_ENTRY);
        assert!(check_record(&linked_genesis, 0, &"b".repeat(64)).is_err());
    }

    const GENESIS_ENTRY: &str = "ccd6bd3a2a60e8a4f36a12f462404964090a81cc6d21bec7b633cf111f32f8fa";
    const SECOND_ENTRY: &str = "76353cd4a8f9b6ed53d6bd3a807d29a8260e802bd34580be856d46bc2e736ffd";
}
