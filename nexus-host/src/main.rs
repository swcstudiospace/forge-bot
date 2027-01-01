// Origin: wanda
//! forge-nexus-host — pilot host tooling for the self-hosted Cognitive Nexus
//! (Forge × ICP programme, W2). Governance (principals, grants, actor
//! bindings) is a control plane reachable only from a host program, never
//! from a KML clause — this binary is that host program.
//!
//! Commands:
//!   bootstrap --db <path>
//!       Install + activate the bundled schema packages, create the estate
//!       principals (D5: forge, cosmo, ove) and grant each assert + recall
//!       actions in the default space. Safe to re-run: principals are
//!       ensured, and a principal whose active grant already covers
//!       those actions gets no second one.
//!   bind --db <path> --principal <forge|cosmo|ove> --actor <concept-id>
//!       Bind a principal to its semantic actor Concept.
//!   probe --db <path> --as <system|forge|cosmo|ove> --file <stmt.kip> [--params <p.json>]
//!       Execute one KIP statement under the chosen session; print the
//!       response status + first result as JSON. Exits non-zero unless
//!       the response status is Succeeded.

use anda_cognitive_nexus::governance::store::{ActorBindingDraft, GrantDraft, PrincipalDraft};
use anda_cognitive_nexus::governance::{AuthContext, SYSTEM_PRINCIPAL};
use anda_cognitive_nexus::nexus::DEFAULT_SPACE;
use anda_cognitive_nexus::profiles::{COGNITIVE_MEMORY, GENERAL_DOMAIN};
use anda_cognitive_nexus::CognitiveNexus;
use anda_db::database::{AndaDB, DBConfig};
use anda_db::storage::StorageConfig;
use anda_kip::Executor as _;
use anda_object_store::MetaStoreBuilder;
use anyhow::{bail, Context, Result};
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

/// The fixed pilot bindings created by `bind` (run-pilot.sh).
fn pilot_actor(short: &str) -> Option<&'static str> {
    match short {
        "forge" => Some("C-1"),
        "cosmo" => Some("C-2"),
        "ove" => Some("C-3"),
        _ => None,
    }
}

/// Parse a --params file: it must be a JSON object. Any other valid
/// JSON value is an error at load time, never silently dropped (which
/// would run the statement with unresolved :parameters).
fn parse_params(raw: &str, path: &str) -> Result<serde_json::Map<String, serde_json::Value>> {
    let value: serde_json::Value = serde_json::from_str(raw)
        .with_context(|| format!("--params file {path} is not valid JSON"))?;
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

/// The pilot server holds an OS file lock on `.anda-nexus-writer.lock` until it exits.
/// Taking the same lock keeps host and server out of one DB whichever starts first, and
/// the kernel drops it when a holder dies, so there is never a stale lock to reclaim.
/// The file itself stays: unlinking it would let a newcomer lock a different inode.
fn acquire_host_writer_lock(db_path: &str) -> Result<std::fs::File> {
    std::fs::create_dir_all(db_path)
        .with_context(|| format!("could not create DB dir {db_path} to acquire writer lock"))?;
    let lock_path = std::path::Path::new(db_path).join(".anda-nexus-writer.lock");
    let lock = std::fs::File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(&lock_path)
        .with_context(|| format!("could not open writer lock {}", lock_path.display()))?;
    lock.try_lock().map_err(|err| {
        anyhow::anyhow!(
            "refusing to open DB at {db_path}: cannot lock {} ({err}); stop the pilot server or other host first",
            lock_path.display()
        )
    })?;
    Ok(lock)
}

/// Exact read-back match: returned principal/actor must equal the
/// requested pair whole — substring matching would let C-1 match
/// C-10 and a requested principal match a longer principal
/// containing it as a prefix.
fn binding_matches(
    returned_principal: &str,
    returned_actor: &str,
    want_principal: &str,
    want_actor: &str,
) -> bool {
    returned_principal == want_principal && returned_actor == want_actor
}

fn validate_principal(short: &str, allowed: &[&str], flag: &str) -> Result<()> {
    if allowed.contains(&short) {
        Ok(())
    } else {
        bail!(
            "{flag} must be one of {} (got {short:?})",
            allowed.join("|")
        )
    }
}

async fn connect(db_path: &str) -> Result<(std::fs::File, CognitiveNexus)> {
    // Lock before opening, and hand the lock to the caller for the whole command.
    let lock_guard = acquire_host_writer_lock(db_path)?;
    // Mirror anda_cognitive_nexus_server's storage stack exactly (its
    // main.rs build_object_store + DBConfig): a plain LocalFileSystem
    // rejects PutMode::Update writes; the server wraps it in a MetaStore
    // (capacity 100_000) with fsync, and configures the DB storage as
    // below. The host must open the DB the same way or bootstrap fails
    // and, worse, could diverge from the server's view of the data.
    // The file lock above (not `lock: None` below) is what keeps writers exclusive.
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
    // Lock first in the tuple so callers bind it first and it drops last:
    // the DB closes before the lock is released.
    Ok((lock_guard, CognitiveNexus::connect(Arc::new(db)).await?))
}

async fn bootstrap(nexus: &CognitiveNexus) -> Result<()> {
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
        // create_grant always adds a row, so look first or a re-run duplicates grants.
        let active = nexus
            .governance()
            .grants_for(DEFAULT_SPACE, &pid, &[])
            .await?;
        if active.iter().any(|grant| {
            PILOT_ACTIONS
                .iter()
                .all(|action| grant.actions.iter().any(|have| have == action))
        }) {
            println!("grant already active for {pid}");
            continue;
        }
        nexus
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
            .with_context(|| format!("grant creation failed for {pid}"))?;
        println!("grant created for {pid}: {} actions", PILOT_ACTIONS.len());
    }
    Ok(())
}

const KNOWN_FLAGS: &[&str] = &[
    "--db",
    "--as",
    "--principal",
    "--actor",
    "--file",
    "--params",
];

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
        } else if KNOWN_FLAGS
            .iter()
            .any(|k| tok.starts_with(&format!("{k}=")))
        {
            let v = tok.split_once('=').map_or("", |(_, v)| v);
            if v.is_empty() || v.starts_with("--") {
                bail!("missing value for {tok:?} (empty or flag-like value)");
            }
            i += 1;
        } else if tok.starts_with('-') {
            bail!(
                "unknown flag {tok:?}; known flags are {}",
                KNOWN_FLAGS.join(", ")
            );
        } else if i == 0 {
            i += 1; // command name (bootstrap|bind|probe)
        } else {
            bail!("unexpected positional argument {tok:?}");
        }
    }
    Ok(())
}

fn flag_value(args: &[String], name: &str) -> Result<Option<String>> {
    // After this every known flag has a usable value and nothing else is present.
    validate_args(args)?;
    let mut found = None;
    let mut i = 0;
    while i < args.len() {
        let (flag, inline) = match args[i].split_once('=') {
            Some((flag, value)) => (flag, Some(value)),
            None => (args[i].as_str(), None),
        };
        if KNOWN_FLAGS.contains(&flag) {
            let value = match inline {
                Some(value) => value,
                None => {
                    i += 1;
                    args[i].as_str()
                }
            };
            if flag == name && found.replace(value.to_string()).is_some() {
                bail!("duplicate flag {name}");
            }
        }
        i += 1;
    }
    Ok(found)
}

fn arg(args: &[String], name: &str) -> Result<String> {
    flag_value(args, name)?.with_context(|| format!("missing required argument {name}"))
}

fn optional_arg(args: &[String], name: &str) -> Result<Option<String>> {
    flag_value(args, name)
}

/// A copied --params file must not let one principal assert as another's actor, and the
/// governance API offers no binding read to check against, so the pilot bindings are
/// enforced here. A statement may bind its actor under any parameter name (:who,
/// :actor_ref, ...), so this walks the whole params tree. Case and padding are ignored.
fn find_foreign_actor_binding(value: &serde_json::Value, expected: &str) -> Option<String> {
    match value {
        serde_json::Value::String(s) => {
            let id = s.trim().to_ascii_uppercase();
            (["C-1", "C-2", "C-3"].contains(&id.as_str()) && id != expected).then_some(id)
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

/// An actor id written literally in the .kip (`by: "C-2"`) skips the params walk, so
/// scan the statement for whole-token C-1/C-2/C-3 references other than `--as`'s own
/// (system exempt). This also refuses a mention inside a payload string: it fails closed
/// rather than parse KIP here.
fn validate_statement_actor(as_who: &str, statement: &str) -> Result<()> {
    let Some(expected) = pilot_actor(as_who) else {
        return Ok(());
    };
    let upper = statement.to_ascii_uppercase();
    let is_word = |b: u8| b.is_ascii_alphanumeric() || b == b'-' || b == b'_';
    let bytes = upper.as_bytes();
    for foreign in ["C-1", "C-2", "C-3"] {
        if foreign == expected {
            continue;
        }
        for (pos, _) in upper.match_indices(foreign) {
            let end = pos + foreign.len();
            if (pos == 0 || !is_word(bytes[pos - 1]))
                && (end >= bytes.len() || !is_word(bytes[end]))
            {
                bail!("statement names foreign actor {foreign} which does not match the pilot binding for --as {as_who} ({expected}); refusing to assert as another principal's actor");
            }
        }
    }
    Ok(())
}

fn validate_params_actor(
    as_who: &str,
    params: &serde_json::Map<String, serde_json::Value>,
) -> Result<()> {
    let Some(expected) = pilot_actor(as_who) else {
        return Ok(());
    };
    // A present-but-malformed `actor` is an error, never silently ignored.
    if let Some(actor) = params.get("actor") {
        actor
            .get("id")
            .and_then(|v| v.as_str())
            .ok_or_else(|| anyhow::anyhow!("--params actor must be an object with a string id"))?;
    }
    if let Some(foreign) = params
        .values()
        .find_map(|v| find_foreign_actor_binding(v, expected))
    {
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
            bootstrap(&nexus).await
        }
        "bind" => {
            let db = arg(&args, "--db")?;
            let short = arg(&args, "--principal")?;
            validate_principal(&short, &["forge", "cosmo", "ove"], "--principal")?;
            let actor = arg(&args, "--actor")?;
            // Refuse before connecting, so an operator typo cannot bind a principal
            // to another's actor concept if governance would permit it.
            let expected_actor = pilot_actor(&short);
            if expected_actor != Some(actor.as_str()) {
                bail!("--actor {actor:?} does not match the pilot binding for --principal {short} ({expected_actor:?}); refusing to bind a mismatched actor");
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
            // `actor_ref` is the id as given; `actor_key` is a normalised endpoint key.
            if !binding_matches(
                &binding.principal_id,
                &binding.actor_ref,
                &principal_id(&short),
                &actor,
            ) {
                bail!(
                    "created binding does not match requested {} -> actor {actor}: {binding:?}",
                    principal_id(&short)
                );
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
            // One file is one command: parse_kip rejects trailing input, so a second
            // statement fails here instead of being skipped.
            let command = anda_kip::parse_kip(&statement)?;
            let mut request = anda_kip::Request::single(statement.as_str());
            request.parameters = params;
            let (_host_lock, nexus) = connect(&db).await?;
            let session = if as_who == "system" {
                nexus.system_session()
            } else {
                nexus.session(AuthContext::principal(principal_id(&as_who)))
            };
            let response = session
                .execute(command, &request, &request.operations[0])
                .await;
            println!("status: {:?}", response.status);
            match response.first_result() {
                Some(v) => println!("{}", serde_json::to_string_pretty(v)?),
                None => println!("(no result)"),
            }
            // Typed variant check, not Debug-string comparison: a
            // rename/removal of Succeeded is a compile error here, and
            // any new status variant falls through to failure.
            if !matches!(response.status, anda_kip::TopLevelStatus::Succeeded) {
                bail!(
                    "probe failed with status {:?}: {:#?}",
                    response.status,
                    response.results
                );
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
        acquire_host_writer_lock, arg, bootstrap, connect, optional_arg, parse_params,
        principal_id, validate_params_actor, validate_principal, validate_statement_actor,
        DEFAULT_SPACE,
    };

    #[test]
    fn one_file_holds_exactly_one_command() {
        assert!(anda_kip::parse_kip("DESCRIBE PROTOCOL").is_ok());
        assert!(anda_kip::parse_kip("DESCRIBE PROTOCOL\nDESCRIBE PROTOCOL").is_err());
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
        assert_eq!(
            arg(&v(&["--db", "x", "--file=f.kip"]), "--file").unwrap(),
            "f.kip"
        );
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
        assert_eq!(
            arg(&v(&["probe", "--db=d", "--as", "forge"]), "--as").unwrap(),
            "forge"
        );
        assert_eq!(arg(&v(&["probe", "--db", "d"]), "--db").unwrap(), "d");
    }

    #[test]
    fn statement_actor_literal_must_match_as_principal() {
        assert!(
            validate_statement_actor("forge", "ASSERT ?a (?s, \"p\", ?o) {by: :actor}").is_ok()
        );
        assert!(
            validate_statement_actor("forge", "ASSERT ?a (?s, \"p\", ?o) {by: \"C-2\"}").is_err()
        );
        assert!(validate_statement_actor("cosmo", "x \"C-2\" y").is_ok());
        assert!(validate_statement_actor("system", "x \"C-2\" y").is_ok());
        assert!(validate_statement_actor("forge", "x C-10 y").is_ok());
        assert!(validate_statement_actor("forge", "x \"c-2\" y").is_err());
    }

    #[test]
    fn params_actor_must_match_as_principal_binding() {
        let p =
            |id: &str| parse_params(&format!(r#"{{"actor":{{"id":"{id}"}}}}"#), "p.json").unwrap();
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
        assert!(
            validate_params_actor("forge", &q(r#"{"who":{"id":"C-1"},"cls":{"id":"C-4"}}"#))
                .is_ok()
        );
        assert!(validate_params_actor("forge", &q(r#"{"actor":"C-1"}"#)).is_err());
        assert!(validate_params_actor("forge", &q(r#"{"who":" c-2 "}"#)).is_err());
    }

    #[test]
    fn principal_allowlist_is_enforced() {
        let bind_allowed = ["forge", "cosmo", "ove"];
        for ok in bind_allowed {
            assert!(validate_principal(ok, &bind_allowed, "--principal").is_ok());
        }
        for bad in ["system", "Forge", "eve", "kip:principal:forge", ""] {
            assert!(
                validate_principal(bad, &bind_allowed, "--principal").is_err(),
                "{bad}"
            );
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
    fn a_server_holding_the_lock_blocks_the_host_and_a_leftover_file_does_not() {
        let dir = temp_lock_dir("server");
        let path = dir.to_str().unwrap();
        // What the pilot server does: open the file and hold an OS lock on it.
        let server = std::fs::File::create(dir.join(".anda-nexus-writer.lock")).unwrap();
        server.try_lock().unwrap();
        assert!(acquire_host_writer_lock(path).is_err());
        // A stopped or killed server leaves the file behind, unlocked.
        drop(server);
        assert!(acquire_host_writer_lock(path).is_ok());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn host_writer_lock_keeps_a_later_server_out_until_dropped() {
        let dir = temp_lock_dir("host");
        let guard = acquire_host_writer_lock(dir.to_str().unwrap()).unwrap();
        let server = std::fs::File::open(dir.join(".anda-nexus-writer.lock")).unwrap();
        assert!(server.try_lock().is_err());
        drop(guard);
        assert!(server.try_lock().is_ok());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[tokio::test]
    async fn bootstrap_rerun_adds_no_second_grant() {
        let dir = temp_lock_dir("bootstrap");
        {
            let (_lock, nexus) = connect(dir.to_str().unwrap()).await.unwrap();
            bootstrap(&nexus).await.unwrap();
            bootstrap(&nexus).await.unwrap();
            for short in ["forge", "cosmo", "ove"] {
                let grants = nexus
                    .governance()
                    .grants_for(DEFAULT_SPACE, &principal_id(short), &[])
                    .await
                    .unwrap();
                assert_eq!(grants.len(), 1, "{short}");
            }
        }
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
