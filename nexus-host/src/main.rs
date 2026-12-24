//! forge-nexus-host — pilot host tooling for the self-hosted Cognitive Nexus
//! (Forge × ICP programme, W2). Governance (principals, grants, actor
//! bindings) is a control plane reachable only from a host program, never
//! from a KML clause — this binary is that host program.
//!
//! Commands:
//!   bootstrap --db <path>
//!       Install + activate the bundled schema packages, create the estate
//!       principals (D5: forge, cosmo, ove) and grant each assert + recall
//!       actions in the default space. Principals are ensured
//!       (idempotent); grant creation is NOT idempotent — re-running
//!       against an existing DB fails closed at grant creation, because
//!       no ensure/read API can verify an existing grant's actions.
//!   bind --db <path> --principal <forge|cosmo|ove> --actor <concept-id>
//!       Bind a principal to its semantic actor Concept.
//!   probe --db <path> --as <system|forge|cosmo|ove> --file <stmt.kip>
//!       Execute one KIP statement under the chosen session; print the
//!       response status + first result as JSON. Exits non-zero unless
//!       the response status is Succeeded.

use anyhow::{bail, Context, Result};
use anda_cognitive_nexus::governance::store::{ActorBindingDraft, GrantDraft, PrincipalDraft};
use anda_cognitive_nexus::governance::{AuthContext, SYSTEM_PRINCIPAL};
use anda_cognitive_nexus::nexus::DEFAULT_SPACE;
use anda_cognitive_nexus::profiles::{COGNITIVE_MEMORY, GENERAL_DOMAIN};
use anda_cognitive_nexus::CognitiveNexus;
use anda_db::database::{AndaDB, DBConfig};
use anda_db::storage::StorageConfig;
use anda_kip::Executor as _;
use anda_object_store::MetaStoreBuilder;
use object_store::local::LocalFileSystem;
use std::sync::Arc;

const PILOT_ACTIONS: &[&str] = &[
    "discover",
    "read",
    "search",
    "project",
    "read_history",
    "create",
    "assert",
    "retract_own",
    "supersede_own",
];

fn principal_id(short: &str) -> String {
    format!("kip:principal:{short}")
}

/// True only for a positive "grant already present" duplicate error.
/// Fail closed on negations ("does not exist", "not found") and on
/// unrelated errors that merely contain "already" ("already locked").
fn is_already_present_grant_error(msg_lower: &str) -> bool {
    const NEGATIONS: &[&str] = &[
        "does not exist",
        "doesn't exist",
        "not exist",
        "no such",
        "not found",
        "already locked",
        "locked",
        "timeout",
        "timed out",
        "denied",
        "invalid",
    ];
    if NEGATIONS.iter().any(|n| msg_lower.contains(n)) {
        return false;
    }
    ["already exists", "already present", "duplicate grant", "duplicate"]
        .iter()
        .any(|p| msg_lower.contains(p))
}

/// Parse a --params file: it must be a JSON object. Any other valid
/// JSON value is an error at load time, never silently dropped (which
/// would run the statement with unresolved :parameters).
fn parse_params(
    raw: &str,
    path: &str,
) -> Result<serde_json::Map<String, serde_json::Value>> {
    let value: serde_json::Value =
        serde_json::from_str(raw).with_context(|| format!("--params file {path} is not valid JSON"))?;
    match value {
        serde_json::Value::Object(map) => Ok(map),
        other => bail!(
            "--params file {path} must contain a JSON object, got {}",
            match other {
                serde_json::Value::Array(_) => "array",
                serde_json::Value::String(_) => "string",
                serde_json::Value::Number(_) => "number",
                serde_json::Value::Bool(_) => "boolean",
                serde_json::Value::Null => "null",
                serde_json::Value::Object(_) => unreachable!(),
            }
        ),
    }
}

/// Probe executes only operations[0]; reject multi-operation files
/// instead of silently skipping every statement after the first.
fn ensure_single_operation(count: usize) -> Result<()> {
    if count == 1 {
        Ok(())
    } else {
        bail!("probe expects exactly one KIP operation in --file, got {count}; split multi-statement files into single-operation probes")
    }
}

/// The pilot server holds a single-writer lock file
/// (.anda-nexus-writer.lock) in the db dir. Direct host invocations
/// must enforce the same server-stopped precondition run-pilot.sh
/// checks, not just comment it: opening the DB with lock: None while
/// the server holds that lock can corrupt/diverge the DB.
#[allow(dead_code)]
fn ensure_server_stopped(db_path: &str) -> Result<()> {
    let lock = std::path::Path::new(db_path).join(".anda-nexus-writer.lock");
    if lock.exists() {
        bail!(
            "refusing to open DB at {db_path}: {} present — pilot server appears running; stop it before running forge-nexus-host (single-writer lock)",
            lock.display()
        );
    }
    Ok(())
}

/// Single-writer lock guard held across the DB open and for the
/// host process's whole command. A bare exists() check before
/// connect() is a check-then-open TOCTOU: a pilot server (or another
/// host process) starting after the check would open the same DB
/// concurrently. Acquiring the very lockfile the server uses with
/// create_new (O_EXCL) is atomic — exactly one contender wins — and
/// holding the created file (and its presence at the server's lock
/// path) for the command's lifetime means a server starting later
/// sees the held lock and refuses instead of opening concurrently.
/// Removed on drop; a killed host leaves the file behind, which
/// fails closed (a human must confirm the server is stopped and
/// remove it) rather than silently allowing a concurrent open.
struct HostWriterLock {
    path: std::path::PathBuf,
    _file: std::fs::File,
}

impl Drop for HostWriterLock {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

fn acquire_host_writer_lock(db_path: &str) -> Result<HostWriterLock> {
    let dir = std::path::Path::new(db_path);
    std::fs::create_dir_all(dir)
        .with_context(|| format!("could not create DB dir {db_path} to acquire writer lock"))?;
    let lock_path = dir.join(".anda-nexus-writer.lock");
    match std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&lock_path)
    {
        Ok(mut file) => {
            use std::io::Write as _;
            let _ = writeln!(file, "{}", std::process::id());
            Ok(HostWriterLock {
                path: lock_path,
                _file: file,
            })
        }
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => bail!(
            "refusing to open DB at {db_path}: {} present — pilot server appears running; stop it before running forge-nexus-host (single-writer lock)",
            lock_path.display()
        ),
        Err(e) => Err(e)
            .with_context(|| format!("could not acquire writer lock {}", lock_path.display())),
    }
}

fn validate_principal(short: &str, allowed: &[&str], flag: &str) -> Result<()> {
    if allowed.contains(&short) {
        Ok(())
    } else {
        bail!("{flag} must be one of {} (got {short:?})", allowed.join("|"))
    }
}

async fn connect(db_path: &str) -> Result<(HostWriterLock, CognitiveNexus)> {
    // Atomically acquire the single-writer lock BEFORE opening and
    // return its guard so the caller holds it for the whole command;
    // a check-then-open with no lock held across the open would let
    // a server starting after the check open the DB concurrently.
    let lock_guard = acquire_host_writer_lock(db_path)?;
    // Mirror anda_cognitive_nexus_server's storage stack exactly (its
    // main.rs build_object_store + DBConfig): a plain LocalFileSystem
    // rejects PutMode::Update writes; the server wraps it in a MetaStore
    // (capacity 100_000) with fsync, and configures the DB storage as
    // below. The host must open the DB the same way or bootstrap fails
    // and, worse, could diverge from the server's view of the data.
    // The writer-lock guard acquired above and held by the caller
    // (not lock: None below) is what enforces server-stopped.
    let local = LocalFileSystem::new_with_prefix(db_path)?.with_fsync(true);
    let store = MetaStoreBuilder::new(local, 100_000).build();
    let db = AndaDB::connect(
        Arc::new(store),
        DBConfig {
            name: "anda_db".to_string(),
            description: "Anda DB".to_string(),
            storage: StorageConfig {
                cache_max_bytes: Some(67_108_864),
                compress_level: 3,
                object_chunk_size: 256 * 1024,
                bucket_overload_size: 1024 * 1024,
                max_small_object_size: 1024 * 1024 * 10,
                ..Default::default()
            },
            lock: None,
        },
    )
    .await?;
    // Lock guard first in the tuple so callers bind it first and it
    // drops last (reverse-declaration drop order): nexus/DB close
    // before the writer lockfile is removed.
    Ok((lock_guard, CognitiveNexus::connect(Arc::new(db)).await?))
}

fn arg(args: &[String], name: &str) -> Result<String> {
    let w = args
        .windows(2)
        .find(|w| w[0] == name)
        .with_context(|| format!("missing required argument {name}"))?;
    // Reject `--db --as forge`: the token after a flag must be its
    // value, never another flag silently taken as the value.
    if w[1].starts_with("--") {
        bail!("missing value for {name} (next token {:?} looks like a flag)", w[1]);
    }
    Ok(w[1].clone())
}

fn optional_arg(args: &[String], name: &str) -> Result<Option<String>> {
    match args.windows(2).find(|w| w[0] == name) {
        None => Ok(None),
        Some(w) if w[1].starts_with("--") => {
            bail!("missing value for {name} (next token {:?} looks like a flag)", w[1])
        }
        Some(w) => Ok(Some(w[1].clone())),
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let cmd = args.first().map(|s| s.as_str()).unwrap_or("");
    match cmd {
        "bootstrap" => {
            let db = arg(&args, "--db")?;
            let (_host_lock, nexus) = connect(&db).await?;
            nexus
                .install_and_activate(
                    &[("bundled", COGNITIVE_MEMORY), ("bundled", GENERAL_DOMAIN)],
                    DEFAULT_SPACE,
                )
                .await?;
            println!("schema packages installed+activated in space {DEFAULT_SPACE}");
            for (short, class, label) in [
                ("forge", "agent", "Forge (Duet review leg)"),
                ("cosmo", "agent", "Cosmo (Super Intelligence)"),
                ("ove", "human", "Ove (owner)"),
            ] {
                let pid = principal_id(short);
                nexus
                    .governance()
                    .ensure_principal(PrincipalDraft {
                        principal_id: pid.clone(),
                        principal_class: class.to_string(),
                        display_name: label.to_string(),
                        ..Default::default()
                    })
                    .await?;
                println!("principal ensured: {pid} ({class})");
                // No ensure_grant/read API is offered, so bootstrap is
                // NOT idempotent for grants: an already-present grant
                // fails closed below (its actions cannot be verified
                // against PILOT_ACTIONS). Re-running bootstrap requires
                // a fresh DB (as run-pilot.sh provides by wiping).
                match nexus
                    .governance()
                    .create_grant(
                        GrantDraft {
                            space_id: DEFAULT_SPACE.to_string(),
                            grantee_principal: pid.clone(),
                            actions: PILOT_ACTIONS.iter().map(|s| s.to_string()).collect(),
                            ..Default::default()
                        },
                        SYSTEM_PRINCIPAL,
                    )
                    .await
                {
                    Ok(_) => println!("grant created for {pid}: {} actions", PILOT_ACTIONS.len()),
                    Err(e) => {
                        let msg = format!("{e:#}").to_lowercase();
                        if is_already_present_grant_error(&msg) {
                            // Fail closed: no pinned-rev API used here
                            // exposes the existing grant, so its actions
                            // cannot be verified against PILOT_ACTIONS.
                            // Never report unverified success.
                            bail!(
                                "grant already present for {pid} but its actions could not be verified against PILOT_ACTIONS; refusing unverified success: {e:#}"
                            );
                        } else {
                            return Err(e);
                        }
                    }
                }
            }
            Ok(())
        }
        "bind" => {
            let db = arg(&args, "--db")?;
            let short = arg(&args, "--principal")?;
            validate_principal(&short, &["forge", "cosmo", "ove"], "--principal")?;
            let actor = arg(&args, "--actor")?;
            let (_host_lock, nexus) = connect(&db).await?;
            let binding = nexus
                .governance()
                .create_binding(
                    ActorBindingDraft {
                        principal_id: principal_id(&short),
                        actor_key: actor.clone(),
                        // "self" + "verified": the principal IS this actor.
                        // An empty/default class makes the gate treat the
                        // principal's own assertions as attributed speech
                        // about a stranger (record_attributed_assertion).
                        binding_class: "self".to_string(),
                        assurance: "verified".to_string(),
                        scope: DEFAULT_SPACE.to_string(),
                    },
                    SYSTEM_PRINCIPAL,
                )
                .await?;
            println!(
                "binding created: {} -> actor {} (binding id {})",
                principal_id(&short),
                actor,
                binding._id
            );
            Ok(())
        }
        "probe" => {
            let db = arg(&args, "--db")?;
            let as_who = arg(&args, "--as")?;
            validate_principal(&as_who, &["system", "forge", "cosmo", "ove"], "--as")?;
            let file = arg(&args, "--file")?;
            let statement = std::fs::read_to_string(&file)?;
            let (_host_lock, nexus) = connect(&db).await?;
            let session = if as_who == "system" {
                nexus.system_session()
            } else {
                nexus.session(AuthContext::principal(&principal_id(&as_who)))
            };
            let mut request = anda_kip::Request::single(statement.as_str());
            // Optional :name parameter bindings (element ids etc.) from a
            // JSON object file: --params <file.json>. KIP `:name` tokens in
            // the statement resolve against these.
            if let Some(params_file) = optional_arg(&args, "--params")? {
                let raw = std::fs::read_to_string(&params_file)?;
                request.parameters = Some(parse_params(&raw, &params_file)?);
            }
            let parsed = anda_kip::parse_kip(&statement)?;
            // `request.operations` is the field execute() indexes ([0]);
            // Request::single() builds it from the statement text, so a
            // multi-statement file yields >1 operations here and must be
            // rejected rather than silently executing only the first.
            ensure_single_operation(request.operations.len())?;
            let response = session
                .execute(parsed, &request, &request.operations[0])
                .await;
            println!("status: {:?}", response.status);
            match response.first_result() {
                Some(v) => println!("{}", serde_json::to_string_pretty(v)?),
                None => println!("(no result)"),
            }
            // Typed variant check, not Debug-string comparison: a
            // rename/removal of Succeeded is a compile error here, and
            // any new status variant falls through to failure.
            if !matches!(response.status, anda_kip::ResponseStatus::Succeeded) {
                bail!("probe failed with status {:?}: {:#?}", response.status, response.results);
            }
            Ok(())
        }
        _ => {
            eprintln!("usage: bootstrap|bind|probe (see file header)");
            std::process::exit(2);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{
        acquire_host_writer_lock, arg, ensure_server_stopped, ensure_single_operation,
        is_already_present_grant_error, optional_arg, parse_params, validate_principal,
    };

    #[test]
    fn grant_error_classification_is_fail_closed() {
        assert!(is_already_present_grant_error("grant already exists"));
        assert!(is_already_present_grant_error("duplicate grant"));
        assert!(!is_already_present_grant_error("grant does not exist"));
        assert!(!is_already_present_grant_error("principal not found"));
        assert!(!is_already_present_grant_error("already locked"));
        assert!(!is_already_present_grant_error("permission denied"));
    }

    #[test]
    fn probe_requires_exactly_one_operation() {
        assert!(ensure_single_operation(1).is_ok());
        assert!(ensure_single_operation(0).is_err());
        assert!(ensure_single_operation(2).is_err());
    }

    #[test]
    fn arg_rejects_flag_as_value_and_missing() {
        let v = |xs: &[&str]| xs.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(arg(&v(&["--db", "d"]), "--db").unwrap(), "d");
        assert!(arg(&v(&["--db", "--as", "forge"]), "--db").is_err());
        assert!(arg(&v(&["--as", "forge"]), "--db").is_err());
        assert!(arg(&v(&["--db"]), "--db").is_err());
        assert!(optional_arg(&v(&["--params", "--db", "d"]), "--params").is_err());
        assert_eq!(optional_arg(&v(&["--db", "d"]), "--params").unwrap(), None);
    }

    #[test]
    fn principal_allowlist_is_enforced() {
        let bind_allowed = ["forge", "cosmo", "ove"];
        for ok in bind_allowed {
            assert!(validate_principal(ok, &bind_allowed, "--principal").is_ok());
        }
        for bad in ["system", "Forge", "eve", "kip:principal:forge", ""] {
            assert!(validate_principal(bad, &bind_allowed, "--principal").is_err(), "{bad}");
        }
        let probe_allowed = ["system", "forge", "cosmo", "ove"];
        assert!(validate_principal("system", &probe_allowed, "--as").is_ok());
        assert!(validate_principal("eve", &probe_allowed, "--as").is_err());
    }

    #[test]
    fn server_lock_file_blocks_connect() {
        let dir = std::env::temp_dir().join(format!(
            "forge-nexus-host-lock-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.to_str().unwrap().to_string();
        assert!(ensure_server_stopped(&path).is_ok());
        std::fs::write(dir.join(".anda-nexus-writer.lock"), "1234").unwrap();
        assert!(ensure_server_stopped(&path).is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn host_writer_lock_is_exclusive_while_held_and_released_on_drop() {
        let dir = std::env::temp_dir().join(format!(
            "forge-nexus-host-acquire-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let path = dir.to_str().unwrap().to_string();
        {
            let _guard = acquire_host_writer_lock(&path).unwrap();
            // A second contender (server or host) cannot also hold it.
            assert!(acquire_host_writer_lock(&path).is_err());
        }
        // Drop released it: a fresh acquire succeeds.
        let _guard = acquire_host_writer_lock(&path).unwrap();
        drop(_guard);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn params_must_be_a_json_object() {
        assert!(parse_params(r#"{"actor":{"id":"C-1"}}"#, "p.json").is_ok());
        for bad in [r#"[1,2]"#, r#""x""#, "42", "null", "true"] {
            assert!(parse_params(bad, "p.json").is_err(), "accepted {bad}");
        }
        assert!(parse_params("{not json", "p.json").is_err());
    }
}
