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
        // Only unlink our own lock: if the path was removed and
        // recreated by a successor holder, its recorded pid is not
        // ours and removing it would permit a concurrent DB open.
        let ours = std::fs::read_to_string(&self.path)
            .ok()
            .and_then(|c| lock_owner_pid(&c));
        if ours == Some(std::process::id()) {
            let _ = std::fs::remove_file(&self.path);
        }
    }
}

/// Host lockfiles carry a bare numeric pid (see below); anything else
/// is foreign/server content whose owner cannot be proven stale.
fn lock_owner_pid(content: &str) -> Option<u32> {
    let t = content.trim();
    if !t.is_empty() && t.bytes().all(|b| b.is_ascii_digit()) {
        t.parse().ok()
    } else {
        None
    }
}

/// Classify a `kill -0` result: success means alive; failure with
/// EPERM (another uid's live pid) also means alive — only ESRCH-style
/// failure (no /proc entry, no permission error) proves the pid dead.
/// Mirrors run-pilot.sh's pid_provably_dead. Unknown spawn failures
/// fail closed (alive) so a lock is never mislabelled stale.
fn pid_alive_from(kill_success: bool, proc_exists: bool, stderr: &str) -> bool {
    if kill_success || proc_exists {
        return true;
    }
    stderr.contains("Operation not permitted")
        || stderr.contains("Permission denied")
        || stderr.contains("EPERM")
}

fn pid_is_alive(pid: u32) -> bool {
    match std::process::Command::new("kill")
        .args(["-0", &pid.to_string()])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .output()
    {
        Ok(out) => pid_alive_from(
            out.status.success(),
            std::path::Path::new(&format!("/proc/{pid}")).exists(),
            &String::from_utf8_lossy(&out.stderr),
        ),
        Err(_) => true,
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
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
            // Distinguish a stale host-owned pid lock from a live
            // server/other holder so the safe recovery is obvious:
            // never blindly `rm` a lock that may belong to the live
            // server. Only a dead host pid proves staleness.
            let owner = std::fs::read_to_string(&lock_path)
                .ok()
                .and_then(|c| lock_owner_pid(&c));
            bail!(match owner {
                Some(pid) if pid_is_alive(pid) => format!(
                    "refusing to open DB at {db_path}: {} held by live pid {pid} (forge-nexus-host or pilot server) — stop that process first; do not remove the lock while it is alive",
                    lock_path.display()
                ),
                Some(pid) => format!(
                    "refusing to open DB at {db_path}: {} is a stale forge-nexus-host lock (pid {pid} is not running; a killed host left it) — after confirming the pilot server is stopped, remove {} manually and retry",
                    lock_path.display(),
                    lock_path.display()
                ),
                None => format!(
                    "refusing to open DB at {db_path}: {} present but carries no recognisable forge-nexus-host pid (pilot server lock or foreign content) — stop the pilot server first; only then remove {} manually if no server is running",
                    lock_path.display(),
                    lock_path.display()
                ),
            })
        }
        Err(e) => Err(e)
            .with_context(|| format!("could not acquire writer lock {}", lock_path.display())),
    }
}

/// Exact read-back match: returned principal/actor must equal the
/// requested pair whole — substring matching would let C-1 match
/// C-10 and a requested principal match a longer principal
/// containing it as a prefix.
fn binding_matches(returned_principal: &str, returned_actor: &str, want_principal: &str, want_actor: &str) -> bool {
    returned_principal == want_principal && returned_actor == want_actor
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

const KNOWN_FLAGS: &[&str] = &["--db", "--as", "--principal", "--actor", "--file", "--params"];

/// Sequential flag scan: `--name value` and `--name=value` forms.
/// Tokens consumed as another known flag's value are skipped, so a
/// value that merely looks like a flag name is not mis-parsed as one.
/// Validate the FULL argument list before any value is returned:
/// unknown flags and stray positionals are errors regardless of
/// position (including after the searched flag, or consumed as
/// another flag's flag-like value), never silently skipped.
fn validate_args(args: &[String]) -> Result<()> {
    let mut i = 0;
    while i < args.len() {
        let tok = &args[i];
        if KNOWN_FLAGS.contains(&tok.as_str()) {
            let v = args
                .get(i + 1)
                .with_context(|| format!("missing value for {tok}"))?;
            if v.starts_with("--") {
                bail!("missing value for {tok} (next token {v:?} looks like a flag)");
            }
            i += 2;
        } else if KNOWN_FLAGS.iter().any(|k| tok.starts_with(&format!("{k}="))) {
            let v = tok.splitn(2, '=').nth(1).unwrap_or("");
            if v.is_empty() || v.starts_with("--") {
                bail!("missing value for {tok:?} (empty or flag-like value)");
            }
            i += 1;
        } else if tok.starts_with('-') {
            bail!("unknown flag {tok:?}; known flags are {}", KNOWN_FLAGS.join(", "));
        } else if i == 0 {
            i += 1; // command name (bootstrap|bind|probe)
        } else {
            bail!("unexpected positional argument {tok:?}");
        }
    }
    Ok(())
}

fn flag_value(args: &[String], name: &str) -> Result<Option<String>> {
    validate_args(args)?;
    let mut i = 0;
    let mut found: Option<String> = None;
    while i < args.len() {
        let tok = &args[i];
        if tok == name {
            if found.is_some() {
                bail!("duplicate flag {name}");
            }
            let v = args
                .get(i + 1)
                .with_context(|| format!("missing value for {name}"))?;
            // Reject `--db --as forge`: the token after a flag must be
            // its value, never another flag silently taken as the value.
            if v.starts_with("--") {
                bail!("missing value for {name} (next token {v:?} looks like a flag)");
            }
            found = Some(v.clone());
            i += 2;
            continue;
        }
        if let Some(v) = tok.strip_prefix(&format!("{name}=")) {
            if found.is_some() {
                bail!("duplicate flag {name}");
            }
            if v.is_empty() {
                bail!("missing value for {name} (--name= with empty value)");
            }
            // Same rule as the space form: a `--`-prefixed value is a
            // missing value, never accepted via `=` while rejected spaced.
            if v.starts_with("--") {
                bail!("missing value for {name} (value {v:?} looks like a flag)");
            }
            found = Some(v.to_string());
            i += 1;
            continue;
        }
        if KNOWN_FLAGS.contains(&tok.as_str()) {
            // A known flag skipped as another flag's name must still
            // have a value token; a trailing valueless flag is an
            // error, not silently "searched flag absent".
            if i + 1 >= args.len() {
                bail!("missing value for {tok}");
            }
            i += 2; // skip this flag and its value token
        } else if KNOWN_FLAGS.iter().any(|k| tok.starts_with(&format!("{k}="))) {
            // Another known flag in --name=value form: validate it
            // like the searched flag's `=` form, then skip it.
            let v = tok.splitn(2, '=').nth(1).unwrap_or("");
            if v.is_empty() || v.starts_with("--") {
                bail!("missing value for {tok:?} (empty or flag-like value)");
            }
            i += 1;
        } else if tok.starts_with('-') {
            // Unknown flag (e.g. a --paramsx/--dbb typo): fail closed
            // instead of treating the intended flag as absent.
            bail!("unknown flag {tok:?}; known flags are {}", KNOWN_FLAGS.join(", "));
        } else if i == 0 {
            i += 1; // command name (bootstrap|bind|probe)
        } else {
            bail!("unexpected positional argument {tok:?}");
        }
    }
    Ok(found)
}

fn arg(args: &[String], name: &str) -> Result<String> {
    flag_value(args, name)?.with_context(|| format!("missing required argument {name}"))
}

fn optional_arg(args: &[String], name: &str) -> Result<Option<String>> {
    flag_value(args, name)
}

/// Pilot bindings created by `bind` (run-pilot.sh): forge=C-1,
/// cosmo=C-2, ove=C-3. A copied --params file must not let one
/// principal assert as another's actor; the governance API offers
/// no binding-read to check against, so enforce the pilot binding
/// for the named actor id when `--as` is not system.
/// Pilot actor concept ids (forge=C-1, cosmo=C-2, ove=C-3). A
/// statement may bind its target actor under any parameter name
/// (:who, :actor_ref, ...), so the binding check walks the whole
/// params tree: any string value or nested `id` naming a pilot
/// actor concept other than `--as`'s own refuses (fail closed).
fn find_foreign_actor_binding(value: &serde_json::Value, expected: &str) -> Option<String> {
    const ACTORS: [&str; 3] = ["C-1", "C-2", "C-3"];
    match value {
        serde_json::Value::String(s) if ACTORS.contains(&s.as_str()) && s != expected => {
            Some(s.clone())
        }
        serde_json::Value::Array(items) => items
            .iter()
            .find_map(|v| find_foreign_actor_binding(v, expected)),
        serde_json::Value::Object(map) => map
            .values()
            .find_map(|v| find_foreign_actor_binding(v, expected)),
        _ => None,
    }
}

/// Statement-literal foreign actor ids (`by: "C-2"` written directly
/// in the .kip instead of via :parameter) bypass the params walk, so
/// scan the statement text for whole-token C-1/C-2/C-3 references and
/// refuse any other than `--as`'s own (system exempt). Whole-token:
/// a neighbouring alphanumeric/`-`/`_` (C-10, xC-1) does not match.
fn validate_statement_actor(as_who: &str, statement: &str) -> Result<()> {
    if as_who == "system" {
        return Ok(());
    }
    let expected = match as_who {
        "forge" => "C-1",
        "cosmo" => "C-2",
        "ove" => "C-3",
        _ => return Ok(()),
    };
    for foreign in ["C-1", "C-2", "C-3"] {
        if foreign == expected {
            continue;
        }
        let bytes = statement.as_bytes();
        let mut start = 0;
        while let Some(rel) = statement[start..].find(foreign) {
            let pos = start + rel;
            let end = pos + foreign.len();
            let before_ok = pos == 0
                || !(bytes[pos - 1].is_ascii_alphanumeric() || bytes[pos - 1] == b'-' || bytes[pos - 1] == b'_');
            let after_ok = end >= bytes.len()
                || !(bytes[end].is_ascii_alphanumeric() || bytes[end] == b'-' || bytes[end] == b'_');
            if before_ok && after_ok {
                bail!("statement names foreign actor {foreign} which does not match the pilot binding for --as {as_who} ({expected}); refusing to assert as another principal's actor");
            }
            start = pos + 1;
        }
    }
    Ok(())
}

fn validate_params_actor(
    as_who: &str,
    params: &serde_json::Map<String, serde_json::Value>,
) -> Result<()> {
    if as_who == "system" {
        return Ok(());
    }
    let expected = match as_who {
        "forge" => "C-1",
        "cosmo" => "C-2",
        "ove" => "C-3",
        _ => return Ok(()),
    };
    // Preserve the shape contract for the canonical "actor" key: a
    // present-but-malformed actor is an error, never silently ignored.
    if let Some(actor) = params.get("actor") {
        actor
            .get("id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow::anyhow!("--params actor must be an object with a string id"))?;
    }
    if let Some(foreign) = find_foreign_actor_binding(
        &serde_json::Value::Object(params.clone()),
        expected,
    ) {
        bail!(
            "--params binds actor {foreign} which does not match the pilot binding for --as {as_who} ({expected}); refusing to assert as another principal's actor"
        );
    }
    Ok(())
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
            // Pilot mapping is fixed (forge=C-1, cosmo=C-2, ove=C-3):
            // refuse a mismatched/unknown actor before connecting, so
            // an operator typo cannot silently bind a principal to
            // another's actor concept if governance permits it.
            let expected_actor = match short.as_str() {
                "forge" => "C-1",
                "cosmo" => "C-2",
                "ove" => "C-3",
                _ => unreachable!("validate_principal already restricted --principal"),
            };
            if actor != expected_actor {
                bail!("--actor {actor:?} does not match the pilot binding for --principal {short} ({expected_actor}); refusing to bind a mismatched actor");
            }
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
            // Read-back: compare binding fields exactly (fields, not
            // Debug substrings — C-1 must not match C-10, nor a
            // requested principal a longer principal containing it).
            if !binding_matches(&binding.principal_id, &binding.actor_key, &principal_id(&short), &actor) {
                bail!("created binding does not match requested {} -> actor {actor}: {binding:?}", principal_id(&short));
            }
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
            // Read + validate --file/--params BEFORE connecting: a bad
            // params/statement file must not open the DB or take the
            // writer lock first. (These paths are operator-supplied on
            // their own machine; validating before connect is the
            // confinement this host tool can offer.)
            let statement = std::fs::read_to_string(&file)?;
            let params_file = optional_arg(&args, "--params")?;
            let params = match &params_file {
                Some(pf) => Some(parse_params(&std::fs::read_to_string(pf)?, pf)?),
                None => None,
            };
            if let Some(p) = &params {
                validate_params_actor(&as_who, p)?;
            }
            validate_statement_actor(&as_who, &statement)?;
            let parsed = anda_kip::parse_kip(&statement)?;
            // Validate BOTH operation lists before connect/execute:
            // parse_kip may normalise differently (comments-only or
            // whitespace second statements) from Request::single's
            // text-derived list, and the two can diverge. Execution
            // indexes request.operations[0], so that vector must be
            // checked too — and must carry the same single operation
            // as the parsed tree — or an empty/divergent request
            // would panic or execute the wrong operation.
            ensure_single_operation(parsed.operations.len())?;
            let mut request = anda_kip::Request::single(statement.as_str());
            // Optional :name parameter bindings (already validated above).
            if let Some(p) = params {
                request.parameters = Some(p);
            }
            ensure_single_operation(request.operations.len())?;
            // No Debug-string equality between the two trees: Debug
            // output can reflect HashMap iteration order, so identical
            // operations could spuriously diverge. Both lists are
            // proven single-operation above, and execution below uses
            // request.operations[0] consistently as `operation`.
            let (_host_lock, nexus) = connect(&db).await?;
            let session = if as_who == "system" {
                nexus.system_session()
            } else {
                nexus.session(AuthContext::principal(&principal_id(&as_who)))
            };
            let operation = request
                .operations
                .first()
                .ok_or_else(|| anyhow::anyhow!("probe request carries no operation"))?;
            let response = session.execute(parsed, &request, operation).await;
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
        acquire_host_writer_lock, arg, ensure_single_operation,
        is_already_present_grant_error, lock_owner_pid, optional_arg, parse_params, pid_alive_from,
        validate_params_actor, validate_principal, validate_statement_actor,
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
        // --flag=value form, empty value rejected; a flag-like token
        // consumed as another flag's value is not re-parsed as a flag.
        assert_eq!(arg(&v(&["--db=d"]), "--db").unwrap(), "d");
        assert!(arg(&v(&["--db="]), "--db").is_err());
        assert!(arg(&v(&["--file", "--db", "x"],), "--db").is_err());
        assert_eq!(arg(&v(&["--db", "x", "--file=f.kip"]), "--file").unwrap(), "f.kip");
        // F-82: duplicates, `=`-form flag-like values, and a trailing
        // valueless known flag are errors, never first-wins/absent.
        assert!(arg(&v(&["--db", "good", "--db", "evil"]), "--db").is_err());
        assert!(arg(&v(&["--db=--as"]), "--db").is_err());
        assert!(arg(&v(&["--db", "d", "--file"]), "--db").is_err());
        // F-103: unknown flags and stray positionals fail closed;
        // a known --flag=value for another flag is still skipped.
        assert!(arg(&v(&["probe", "--db", "d", "--paramsx", "p.json"]), "--db").is_err());
        assert!(arg(&v(&["probe", "--db", "d", "--dbb", "x"]), "--db").is_err());
        assert!(arg(&v(&["probe", "--db", "d", "--paramsx=p.json"]), "--db").is_err());
        assert!(arg(&v(&["probe", "--db", "d", "stray"]), "--db").is_err());
        assert_eq!(arg(&v(&["probe", "--db=d", "--as", "forge"]), "--as").unwrap(), "forge");
        assert_eq!(arg(&v(&["probe", "--db", "d"]), "--db").unwrap(), "d");
    }

    #[test]
    fn statement_actor_literal_must_match_as_principal() {
        assert!(validate_statement_actor("forge", "ASSERT ?a (?s, \"p\", ?o) {by: :actor}").is_ok());
        assert!(validate_statement_actor("forge", "ASSERT ?a (?s, \"p\", ?o) {by: \"C-2\"}").is_err());
        assert!(validate_statement_actor("cosmo", "x \"C-2\" y").is_ok());
        assert!(validate_statement_actor("system", "x \"C-2\" y").is_ok());
        assert!(validate_statement_actor("forge", "x C-10 y").is_ok());
    }

    #[test]
    fn lock_owner_pid_parses_only_bare_host_pids() {
        assert_eq!(lock_owner_pid("1234\n"), Some(1234));
        assert_eq!(lock_owner_pid("1234 server"), None);
        assert_eq!(lock_owner_pid(""), None);
        assert_eq!(lock_owner_pid("server"), None);
    }

    #[test]
    fn params_actor_must_match_as_principal_binding() {
        let p = |id: &str| parse_params(&format!(r#"{{"actor":{{"id":"{id}"}}}}"#, "p.json").unwrap();
        assert!(validate_params_actor("forge", &p("C-1")).is_ok());
        assert!(validate_params_actor("forge", &p("C-2")).is_err());
        assert!(validate_params_actor("ove", &p("C-3")).is_ok());
        assert!(validate_params_actor("system", &p("C-2")).is_ok());
        assert!(validate_params_actor("forge", &parse_params("{}", "p.json").unwrap()).is_ok());
        // F-75: the actor bound under any other parameter name (object
        // id or bare string, nested or in a list) is checked too.
        let q = |raw: &str| parse_params(raw, "p.json").unwrap();
        assert!(validate_params_actor("forge", &q(r#"{"who":{"id":"C-2"}}"#)).is_err());
        assert!(validate_params_actor("forge", &q(r#"{"actor_ref":"C-3"}"#)).is_err());
        assert!(validate_params_actor("cosmo", &q(r#"{"wrap":[{"id":"C-1"}]}"#)).is_err());
        assert!(validate_params_actor("forge", &q(r#"{"who":{"id":"C-1"},"cls":{"id":"C-4"}}"#)).is_ok());
        assert!(validate_params_actor("forge", &q(r#"{"actor":"C-1"}"#)).is_err());
    }

    #[test]
    fn pid_alive_distinguishes_eperm_from_esrch() {
        // F-76: EPERM / a live /proc entry means another uid's live
        // pid, never provably dead; only ESRCH-style failure is dead.
        assert!(pid_alive_from(true, false, ""));
        assert!(pid_alive_from(false, true, "kill: (1): No such process"));
        assert!(pid_alive_from(false, false, "kill: (1): Operation not permitted"));
        assert!(pid_alive_from(false, false, "EPERM"));
        assert!(!pid_alive_from(false, false, "kill: (1): No such process"));
        assert!(!pid_alive_from(false, false, ""));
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

    fn temp_lock_dir(label: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "forge-nexus-host-{label}-test-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn foreign_server_lockfile_content_blocks_acquire() {
        // F-104: the real path's foreign/server-content branch (no
        // recognisable host pid in the lockfile) must refuse.
        let dir = temp_lock_dir("foreign");
        std::fs::write(dir.join(".anda-nexus-writer.lock"), "server lock\n").unwrap();
        match acquire_host_writer_lock(dir.to_str().unwrap()) {
            Ok(_) => panic!("foreign lockfile content must block acquire"),
            Err(e) => assert!(
                format!("{e:#}").contains("no recognisable"),
                "{e:#}"
            ),
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn stale_host_lockfile_content_blocks_acquire() {
        // F-104: a dead host pid in the lockfile is the stale branch;
        // it refuses with manual-removal guidance, never auto-removes.
        let dir = temp_lock_dir("stale");
        let mut child = std::process::Command::new("true").spawn().unwrap();
        let pid = child.id();
        child.wait().unwrap();
        std::fs::write(
            dir.join(".anda-nexus-writer.lock"),
            format!("{pid}\n"),
        )
        .unwrap();
        match acquire_host_writer_lock(dir.to_str().unwrap()) {
            Ok(_) => panic!("stale lockfile content must block acquire"),
            Err(e) => assert!(
                format!("{e:#}").contains("stale forge-nexus-host lock"),
                "{e:#}"
            ),
        }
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
