#!/bin/bash
# Forge x ICP W2 — Cognitive Nexus pilot bring-up, one clean pass.
# Idempotent by construction: wipes the pilot DB and rebuilds it.
# set -e/pipefail: any failed step (bootstrap, probe, bind, seed) aborts
# the run instead of being discarded by a pipe to head.
set -eu -o pipefail
# Paths resolve relative to this script/repo (fresh-clone reproducible);
# runtime state dirs keep $HOME defaults but are env-overridable.
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
# HOME must be a non-empty path: the $D/$LOG defaults below and the
# "$HOME"/* guards later use it, so unset crashes under set -u and
# empty would expand "$HOME"/* to /* (whitelisting system paths).
if [ -z "${HOME:-}" ]; then
  echo "ERROR: HOME must be set to a non-empty path to run run-pilot.sh" >&2; exit 1
fi
H=${FORGE_NEXUS_HOST:-$SCRIPT_DIR/target/release/forge-nexus-host}
D=${FORGE_NEXUS_DB:-$HOME/forge-icp-nexus/db}
K=$SCRIPT_DIR/kip
LOG=${FORGE_NEXUS_LOG:-$HOME/forge-icp-stage/pilot-run.log}
# Pre-flight BEFORE any destructive step: verify the host binary and
# the KIP directory exist, so a wrong-layout checkout fails here
# instead of destroying the existing pilot DB at $D and then failing.
# Build provenance: the default binary must be built from the
# committed Cargo.lock (`cargo build --release --locked`, a no-op when
# fresh). With FORGE_NEXUS_HOST set the operator attests its provenance.
if [ -z "${FORGE_NEXUS_HOST:-}" ]; then
  command -v cargo >/dev/null 2>&1 || { echo "ERROR: cargo required to build forge-nexus-host with --locked (or set FORGE_NEXUS_HOST to a prebuilt binary)" >&2; exit 1; }
  (cd "$SCRIPT_DIR" && cargo build --release --locked) || { echo "ERROR: cargo build --release --locked failed" >&2; exit 1; }
fi
[ -x "$H" ] || { echo "ERROR: host binary not executable: $H (build nexus-host with cargo build --release --locked or set FORGE_NEXUS_HOST)" >&2; exit 1; }
[ -d "$K" ] || { echo "ERROR: KIP directory not found: $K" >&2; exit 1; }
# $D sanity guard BEFORE any destructive step (the rm -rf at the wipe
# below): D is env-overridable via FORGE_NEXUS_DB, and a mistyped
# override (/, $HOME, the repo/script directory, a system directory, a
# relative path) would otherwise be recursively deleted. Canonicalise
# (resolving //, trailing /, and ..) when realpath is available, then
# refuse empty/non-absolute paths, system/home/repo directories,
# paths inside or an ancestor of the script/repo or $HOME, and an
# existing non-directory. The default $HOME/forge-icp-nexus/db, and a
# not-yet-existing override path, pass (bootstrap creates it).
# SCRIPT_DIR, REPO_ROOT and $HOME are canonicalised the same way as
# $D so every comparison below is physical-vs-physical; a logical
# comparator reached through a symlink would otherwise miss a
# canonical $D that is exactly $HOME/repo/an ancestor of them.
REPO_ROOT=$(dirname "$SCRIPT_DIR")
# realpath is mandatory: without canonicalisation the guards below
# degenerate to textual prefix matches and '..' segments escape
# them (e.g. $HOME/forge-icp-nexus/db/../../<user> textually matches
# the allowed $HOME/* prefix yet resolves to $HOME itself, which the
# wipe would then delete). Refuse rather than fall back to textual
# checks.
if ! command -v realpath >/dev/null 2>&1; then
  echo "ERROR: realpath is required to canonicalise FORGE_NEXUS_DB/FORGE_NEXUS_LOG before the wipe; refusing to run with textual-only path checks" >&2; exit 1
fi
# Absoluteness MUST be checked before realpath -m: canonicalising a
# relative override first would silently resolve it against the
# invocation cwd, making the /* checks below unreachable for it and
# the rm -rf target cwd-dependent.
case $D in
  /*) ;;
  *) echo "ERROR: FORGE_NEXUS_DB must be a non-empty absolute path (got: $D)" >&2; exit 1 ;;
esac
if [ -n "$D" ]; then D=$(realpath -m "$D"); fi
SCRIPT_DIR=$(realpath -m "$SCRIPT_DIR")
REPO_ROOT=$(realpath -m "$REPO_ROOT")
HOME=$(realpath -m "$HOME")
if [ -z "$LOG" ]; then
  echo "ERROR: FORGE_NEXUS_LOG must be a non-empty path" >&2; exit 1
fi
case $LOG in
  /*) ;;
  *) echo "ERROR: FORGE_NEXUS_LOG must be a non-empty absolute path (got: $LOG)" >&2; exit 1 ;;
esac
LOG=$(realpath -m "$LOG")
case $D in
  /*) ;;
  *) echo "ERROR: FORGE_NEXUS_DB must be a non-empty absolute path (got: $D)" >&2; exit 1 ;;
esac
case $D in
  /|/bin|/boot|/dev|/etc|/home|/lib|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|"$HOME"|"$REPO_ROOT")
    echo "ERROR: refusing: FORGE_NEXUS_DB=$D is a system, home, or repo directory, not a pilot DB path" >&2; exit 1 ;;
  "$REPO_ROOT"/*)
    echo "ERROR: refusing: FORGE_NEXUS_DB=$D is inside the repo directory $REPO_ROOT" >&2; exit 1 ;;
esac
# System-tree subdirectories (e.g. /etc/<path>) are refused too, not
# just the exact entries above; /tmp/<path> scratch and the $HOME
# subtree (the default $HOME/forge-icp-nexus/db) remain allowed.
case $D in
  /bin/*|/boot/*|/dev/*|/etc/*|/lib/*|/opt/*|/proc/*|/root/*|/run/*|/sbin/*|/srv/*|/sys/*|/usr/*|/var/*|/home/*)
    case $D in
      "$HOME"/*) ;;
      *) echo "ERROR: refusing: FORGE_NEXUS_DB=$D is inside a system directory, not a pilot DB path" >&2; exit 1 ;;
    esac ;;
esac
case $REPO_ROOT in
  "$D"/*) echo "ERROR: refusing: FORGE_NEXUS_DB=$D is an ancestor of the repo directory $REPO_ROOT (rm -rf would delete it)" >&2; exit 1 ;;
esac
case $SCRIPT_DIR in
  "$D"/*) echo "ERROR: refusing: FORGE_NEXUS_DB=$D is an ancestor of the script/repo directory $SCRIPT_DIR (rm -rf would delete it)" >&2; exit 1 ;;
esac
case $HOME in
  "$D"/*) echo "ERROR: refusing: FORGE_NEXUS_DB=$D is an ancestor of \$HOME (rm -rf would delete it)" >&2; exit 1 ;;
esac
if [ -e "$D" ] && [ ! -d "$D" ]; then
  echo "ERROR: FORGE_NEXUS_DB=$D exists and is not a directory" >&2; exit 1
fi
# $LOG gets the same path refusals as $D above: tee truncates the log
# when it opens it, so a mistyped override naming an existing writable
# file in the repo/system tree would destroy that file. Refuse
# system/home/repo directories, paths inside the repo or a system
# subtree (with the $HOME subtree, home of the default log, allowed),
# and ancestors of the repo/script/$HOME.
case $LOG in
  /*) ;;
  *) echo "ERROR: FORGE_NEXUS_LOG must be a non-empty absolute path (got: $LOG)" >&2; exit 1 ;;
esac
case $LOG in
  /|/bin|/boot|/dev|/etc|/home|/lib|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/var|"$HOME"|"$REPO_ROOT")
    echo "ERROR: refusing: FORGE_NEXUS_LOG=$LOG is a system, home, or repo directory, not a pilot log path" >&2; exit 1 ;;
  "$REPO_ROOT"/*)
    echo "ERROR: refusing: FORGE_NEXUS_LOG=$LOG is inside the repo directory $REPO_ROOT" >&2; exit 1 ;;
esac
case $LOG in
  /bin/*|/boot/*|/dev/*|/etc/*|/lib/*|/opt/*|/proc/*|/root/*|/run/*|/sbin/*|/srv/*|/sys/*|/usr/*|/var/*|/home/*)
    case $LOG in
      "$HOME"/*) ;;
      *) echo "ERROR: refusing: FORGE_NEXUS_LOG=$LOG is inside a system directory, not a pilot log path" >&2; exit 1 ;;
    esac ;;
esac
case $REPO_ROOT in
  "$LOG"/*) echo "ERROR: refusing: FORGE_NEXUS_LOG=$LOG is an ancestor of the repo directory $REPO_ROOT" >&2; exit 1 ;;
esac
case $SCRIPT_DIR in
  "$LOG"/*) echo "ERROR: refusing: FORGE_NEXUS_LOG=$LOG is an ancestor of the script/repo directory $SCRIPT_DIR" >&2; exit 1 ;;
esac
case $HOME in
  "$LOG"/*) echo "ERROR: refusing: FORGE_NEXUS_LOG=$LOG is an ancestor of \$HOME" >&2; exit 1 ;;
esac
# The log is opened (truncating) only after the writer lock below; a
# log inside $D would be deleted by the wipe, leaving tee writing to
# an unlinked inode, so refuse it here during pre-flight.
case $LOG in
  "$D"|"$D"/*)
    echo "ERROR: refusing: FORGE_NEXUS_LOG=$LOG is inside FORGE_NEXUS_DB=$D (the wipe would delete it under tee)" >&2; exit 1 ;;
esac
if [ -d "$LOG" ]; then
  echo "ERROR: FORGE_NEXUS_LOG=$LOG is an existing directory, not a log file path" >&2; exit 1
fi
# $HOME subtrees need more than "under $HOME": a mistyped
# FORGE_NEXUS_DB=$HOME/.ssh (or $HOME/.cargo, $HOME/.config/...) would
# pass every guard above and be rm -rf'd. Under $HOME require at
# least two components below $HOME and refuse any dotfile/sensitive
# component (e.g. .ssh, .cargo, .gnupg) anywhere in the relative path.
check_home_path() {
  case $2 in "$HOME"/*) ;; *) return 0 ;; esac
  local rel=${2#"$HOME"/} comp
  local -a _parts=()
  IFS='/' read -ra _parts <<< "$rel"
  if [ "${#_parts[@]}" -lt "$3" ]; then
    echo "ERROR: refusing: $1=$2 is under \$HOME but fewer than $3 levels deep; use a dedicated path such as \$HOME/forge-icp-nexus/db" >&2; exit 1
  fi
  for comp in "${_parts[@]}"; do
    case $comp in
      .*) echo "ERROR: refusing: $1=$2 contains dotfile/sensitive component '$comp' under \$HOME" >&2; exit 1 ;;
    esac
  done
}
check_home_path FORGE_NEXUS_DB "$D" 2
check_home_path FORGE_NEXUS_LOG "$LOG" 2
mkdir -p "$(dirname "$D")"

# Atomic writer lock held for the whole wipe+bootstrap sequence
# beside $D (not inside $D, so the wipe cannot delete it and each host
# invocation still sees only the server lock). flock on an fd held for
# the whole run is atomic and kernel-released on holder death, so no
# stale-lock reclaim race exists: two starters cannot both acquire,
# and a crashed holder never leaves a lock to race over. The lockfile
# itself is deliberately left behind on release — unlinking a flock
# file while/after holding it would let a new opener lock a fresh
# inode concurrently. Falls back to mkdir only where flock is absent,
# refusing (never racing to reclaim) a lock whose pid cannot be
# proven dead-and-still-that-lockdir.
WRITER_LOCKFILE="$(dirname "$D")/.forge-nexus-host-writer.lock"
WRITER_LOCKDIR="$(dirname "$D")/.forge-nexus-host-writer.lockdir"
pid_provably_dead() {
  # kill -0 fails with EPERM for a live pid owned by another uid as
  # well as with ESRCH for a dead one; only treat the pid as dead
  # when it is provably gone (no /proc/<pid> on Linux, else a
  # non-EPERM kill error), never on EPERM alone.
  local pid=$1 err
  if kill -0 "$pid" 2>/dev/null; then return 1; fi
  if [ -d /proc ]; then [ ! -e "/proc/$pid" ]; return; fi
  err=$(kill -0 "$pid" 2>&1 >/dev/null || true)
  case $err in
    *"Operation not permitted"*|*"Permission denied"*|*"EPERM"*) return 1 ;;
  esac
  return 0
}
WRITER_LOCK_FD=""
acquire_writer_lock() {
  if command -v flock >/dev/null 2>&1; then
    # Append mode, not >: truncating on open would erase the current
    # holder's pid before the flock attempt, so a contender could
    # never report who holds the lock. Truncate only once held.
    # Dynamic {fd} allocation (not fixed fd 9): bash marks these
    # close-on-exec, so host children spawned by the body do not
    # inherit the lock fd / open file description.
    exec {WRITER_LOCK_FD}>>"$WRITER_LOCKFILE"
    if ! flock -n "$WRITER_LOCK_FD"; then
      echo "ERROR: writer lock $WRITER_LOCKFILE held by pid $(cat "$WRITER_LOCKFILE" 2>/dev/null || echo '<unknown>') — another run-pilot/host run is active; stop it first" >&2
      exec {WRITER_LOCK_FD}>&-; WRITER_LOCK_FD=""
      return 1
    fi
    : > "$WRITER_LOCKFILE"
    printf '%s\n' "$$" >&"$WRITER_LOCK_FD"
    return 0
  fi
  local attempt pid trash reaped
  for attempt in 1 2; do
    if mkdir "$WRITER_LOCKDIR" 2>/dev/null; then
      printf '%s\n' "$$" > "$WRITER_LOCKDIR/pid"; return 0
    fi
    pid=$(cat "$WRITER_LOCKDIR/pid" 2>/dev/null || true)
    case $pid in
      ''|*[!0-9]*) ;;
      *) if pid_provably_dead "$pid"; then
           # Reclaim by atomic rename to a unique trash path, then
           # verify the renamed dir still carries the dead pid we
           # targeted before deleting it. If it carries any other
           # pid, a competing starter recreated the lockdir after
           # our read: restore it (only into the still-absent
           # lockdir) and refuse instead of deleting a live lock.
           trash="$WRITER_LOCKDIR.reclaim.$$.$attempt"
           if mv "$WRITER_LOCKDIR" "$trash" 2>/dev/null; then
             reaped=$(cat "$trash/pid" 2>/dev/null || true)
             if [ "$reaped" = "$pid" ]; then
               rm -rf "$trash"; continue
             fi
             if [ ! -e "$WRITER_LOCKDIR" ]; then mv "$trash" "$WRITER_LOCKDIR" 2>/dev/null || true; fi
           fi
         fi ;;
    esac
    echo "ERROR: writer lock $WRITER_LOCKDIR held by pid ${pid:-<unknown>} — another run-pilot/host run is active; stop it first" >&2
    return 1
  done
  echo "ERROR: could not acquire writer lock $WRITER_LOCKDIR" >&2; return 1
}
release_writer_lock() {
  # The body below runs in a pipeline subshell (piped to tee), where
  # SERVER_LOCK_HELD is its own copy; also reclaim a server lockfile
  # carrying this script's own pid (written by acquire_server_lock).
  local _spid=""
  if [ -f "$D/.anda-nexus-writer.lock" ]; then
    _spid=$(tr -d '[:space:]' < "$D/.anda-nexus-writer.lock" 2>/dev/null || true)
    if [ "$_spid" = "$$" ]; then rm -f "$D/.anda-nexus-writer.lock" 2>/dev/null || true; fi
  fi
  if [ "${SERVER_LOCK_HELD:-0}" = "1" ]; then
    rm -f "$D/.anda-nexus-writer.lock" 2>/dev/null || true
    SERVER_LOCK_HELD=0
  fi
  if [ -n "${WRITER_LOCK_FD:-}" ]; then
    flock -u "$WRITER_LOCK_FD" 2>/dev/null || true
    exec {WRITER_LOCK_FD}>&- 2>/dev/null || true
    WRITER_LOCK_FD=""
  elif ! command -v flock >/dev/null 2>&1 && [ "$(cat "$WRITER_LOCKDIR/pid" 2>/dev/null || true)" = "$$" ]; then
    rm -rf "$WRITER_LOCKDIR"
  fi
}
acquire_writer_lock
trap release_writer_lock EXIT
# Open (truncate) the log only now, after the writer lock: opening
# it earlier let a run refused for a lock conflict destroy the
# active run's log, and a mistyped override truncate an unrelated
# writable file even though this run then refused to proceed.
mkdir -p "$(dirname "$LOG")"
# No `exec > >(tee ...)`: process-substitution tee is async and can
# lose the tail (and race lock release) at exit. The body runs as
# run_pilot_body piped to tee below; bash waits for tee to flush
# before the EXIT trap releases any lock.

# The host must run only while the pilot server is stopped: the server
# holds the single-writer lock (.anda-nexus-writer.lock) in $D, and
# wiping/writing under a live server risks corruption or divergence.
# Acquire that very lockfile atomically (create_new via noclobber)
# BEFORE the wipe and hold it across it: a mere existence check
# immediately before rm -rf is a check-then-delete race — a server
# starting between check and wipe would have its lockfile and DB
# deleted beneath it, and bootstrap's create_new would then succeed
# concurrently on the same path. Holding the created lockfile across
# the wipe excludes server startup for the whole check+wipe; it is
# released immediately before bootstrap, whose own create_new in
# connect() then re-acquires it atomically (a server winning that
# instant makes bootstrap fail closed, never run concurrently).
SERVER_LOCK_HELD=0
acquire_server_lock() {
  mkdir -p "$D"
  local attempt pid trash reaped
  for attempt in 1 2; do
    if ( set -C; : > "$D/.anda-nexus-writer.lock" ) 2>/dev/null; then
      printf '%s\n' "$$" > "$D/.anda-nexus-writer.lock"
      SERVER_LOCK_HELD=1
      return 0
    fi
    # Stale-lock recovery: a crashed holder (SIGKILL skips cleanup)
    # leaves the pidfile behind. Reclaim only when the recorded pid
    # is numeric and provably not running; a live pid (possibly a
    # recycled unrelated process) or unrecognised content refuses.
    pid=$(tr -d '[:space:]' < "$D/.anda-nexus-writer.lock" 2>/dev/null || true)
    case $pid in
      ''|*[!0-9]*)
        echo "ERROR: $D/.anda-nexus-writer.lock present with no recognisable pid (server lock or foreign content) — refusing to remove it; stop the pilot server, then remove the file manually only if no server is running" >&2
        return 1 ;;
    esac
    if ! pid_provably_dead "$pid"; then
      echo "ERROR: $D/.anda-nexus-writer.lock held by live pid $pid — pilot server appears running; stop it before re-running run-pilot.sh" >&2
      return 1
    fi
    if [ "$attempt" = "2" ]; then
      echo "ERROR: stale lock $D/.anda-nexus-writer.lock (dead pid $pid) reappeared after reclaim; refusing to proceed" >&2
      return 1
    fi
    echo "WARNING: removing stale server lock $D/.anda-nexus-writer.lock — recorded pid $pid is not running (crashed holder)" >&2
    # Reclaim by atomic rename to a unique trash path, then verify
    # the renamed file still carries the dead pid we targeted before
    # deleting it (as the writer-lockdir reclaim above). If it
    # carries any other pid, a successor starter recreated the lock
    # after our read: restore it (only into the still-absent lock
    # path) and refuse instead of deleting a live successor's lock.
    trash="$D/.anda-nexus-writer.lock.reclaim.$$.$attempt"
    if mv "$D/.anda-nexus-writer.lock" "$trash" 2>/dev/null; then
      reaped=$(tr -d '[:space:]' < "$trash" 2>/dev/null || true)
      if [ "$reaped" = "$pid" ]; then
        rm -f "$trash"; continue
      fi
      if [ ! -e "$D/.anda-nexus-writer.lock" ]; then mv "$trash" "$D/.anda-nexus-writer.lock" 2>/dev/null || true; fi
      echo "ERROR: stale server lock $D/.anda-nexus-writer.lock changed during reclaim (reaped pid ${reaped:-<empty>}, expected dead pid $pid) — refusing to remove a possibly live successor lock; stop any server and re-run" >&2
      return 1
    fi
  done
  return 1
}
release_server_lock() {
  # Pidfile fallback: the body runs in a pipeline subshell, so a
  # caller in the parent shell sees its own SERVER_LOCK_HELD copy
  # (still 0) while the subshell that acquired the lock set its
  # copy to 1. The lockfile carries $$ (parent pid, unchanged in
  # subshells), so reclaim by pid match when the flag is absent.
  local _pid=""
  if [ "${SERVER_LOCK_HELD:-0}" = "1" ]; then
    rm -f "$D/.anda-nexus-writer.lock"
    SERVER_LOCK_HELD=0
  elif [ -f "$D/.anda-nexus-writer.lock" ]; then
    _pid=$(tr -d '[:space:]' < "$D/.anda-nexus-writer.lock" 2>/dev/null || true)
    if [ "$_pid" = "$$" ]; then rm -f "$D/.anda-nexus-writer.lock"; fi
  fi
}

# Binds and seed params hardcode C-1..C-8 by creation order, so verify
# each CREATE CONCEPT probe actually yielded its expected id before
# use. Exact-token match only: C-1 must not match C-10. $3 (optional)
# is the expected concept name, verifying the name-to-id mapping.
check_id() {
  # Anchor to structured probe JSON (everything after the status
  # line) and to byte offsets: the expected id and name must occur
  # as complete JSON strings (fixed-string match, so C-1 cannot
  # match inside C-10 or an evidence payload), and together they
  # must precede every other quoted C-<n> token. Mere presence
  # somewhere would also pass when an embedded reference to a
  # different concept appears before (or between) the created
  # concept's id/name; requiring the pair first proves the mapping.
  local json=${2#*$'\n'} idpos namepos otherpos pair_end off tok rest
  idpos=$(printf '%s\n' "$json" | grep -boF -- "\"$1\"" | head -n 1 | cut -d: -f1 || true)
  if [ -z "$idpos" ]; then
    echo "ERROR: expected concept id \"$1\" (complete JSON string) in probe output, got: $2" >&2; exit 1
  fi
  pair_end=$idpos
  if [ -n "${3:-}" ]; then
    namepos=$(printf '%s\n' "$json" | grep -boF -- "\"$3\"" | head -n 1 | cut -d: -f1 || true)
    if [ -z "$namepos" ]; then
      echo "ERROR: expected concept name \"$3\" (complete JSON string) for $1 in probe output, got: $2" >&2; exit 1
    fi
    if [ "$namepos" -gt "$pair_end" ]; then pair_end=$namepos; fi
  fi
  otherpos=""
  while IFS=: read -r off tok; do
    [ -n "$off" ] || continue
    if [ "$tok" != "\"$1\"" ]; then otherpos=$off; break; fi
  done <<EOF
$(printf '%s\n' "$json" | grep -boE '"C-[0-9]+"' || true)
EOF
  if [ -n "$otherpos" ] && [ "$otherpos" -le "$pair_end" ]; then
    echo "ERROR: concept id \"$1\"/name is not the first concept pair in probe output (another C-<n> token precedes or intervenes); cannot prove the id-name mapping, got: $2" >&2; exit 1
  fi
}

# Classes are created in one statement: verify each expected pair
# (C-4,"class: codebase invariant")...(C-8,"class: gate state")
# occurs as complete JSON strings and that the pairs do not
# interleave: pair i's id and name (in either field order) must
# both precede pair i+1's. First-occurrence order over the whole
# output alone would pass when an embedded reference to another
# concept (C-1..C-3, an evidence payload) precedes the creations;
# restricting to the C-4..C-8 ids/names and requiring
# non-interleaving pairs proves each creation maps as hardcoded.
check_classes_ordered() {
  local json=${1#*$'\n'} prev_end=0 i id name idpos namepos pair_min pair_end off tok otherpos
  local -a _ids=(4 5 6 7 8)
  local -a _names=("class: codebase invariant" "class: recurring defect pattern" "class: repo convention" "class: tooling fact" "class: gate state")
  for i in 0 1 2 3 4; do
    id="C-${_ids[$i]}"; name=${_names[$i]}
    idpos=$(printf '%s\n' "$json" | grep -boF -- "\"$id\"" | head -n 1 | cut -d: -f1 || true)
    namepos=$(printf '%s\n' "$json" | grep -boF -- "\"$name\"" | head -n 1 | cut -d: -f1 || true)
    if [ -z "$idpos" ] || [ -z "$namepos" ]; then
      echo "ERROR: expected class pair $id / \"$name\" (complete JSON strings) in classes probe output, got: $1" >&2; exit 1
    fi
    pair_min=$idpos; pair_end=$idpos
    if [ "$namepos" -lt "$pair_min" ]; then pair_min=$namepos; fi
    if [ "$namepos" -gt "$pair_end" ]; then pair_end=$namepos; fi
    if [ "$pair_min" -le "$prev_end" ]; then
      echo "ERROR: class pairs out of order/interleaved at $id / \"$name\" (expected C-4..C-8 paired in creation order), got: $1" >&2; exit 1
    fi
    # Like check_id: no OTHER quoted C-<n> token (C-1..C-3 or another
    # class id) may precede/intervene this pair within its own window
    # (prev_end, pair_end] — tokens from earlier verified pairs sit at
    # or before prev_end and are legitimate. An embedded echo/reference
    # in this window would otherwise shift pair_min and pass with a
    # wrong id-name mapping.
    otherpos=""
    while IFS=: read -r off tok; do
      [ -n "$off" ] || continue
      if [ "$tok" != "\"$id\"" ] && [ "$off" -gt "$prev_end" ] && [ "$off" -le "$pair_end" ]; then otherpos=$off; break; fi
    done <<EOF
$(printf '%s\n' "$json" | grep -boE '"C-[0-9]+"' || true)
EOF
    if [ -n "$otherpos" ]; then
      echo "ERROR: class pair $id / \"$name\" is not the first concept pair in probe output (another C-<n> token precedes or intervenes); cannot prove the id-name mapping, got: $1" >&2; exit 1
    fi
    prev_end=$pair_end
  done
}

run_pilot_body() {
echo "=== wipe + bootstrap ==="
acquire_server_lock
# Release in this (sub)shell, where SERVER_LOCK_HELD=1 is visible,
# if the wipe below fails before the explicit release; the parent
# EXIT trap only sees its own copy (0) and falls back to the pidfile.
trap release_server_lock EXIT
find "$D" -mindepth 1 -maxdepth 1 ! -name '.anda-nexus-writer.lock' -exec rm -rf -- {} +
release_server_lock
"$H" bootstrap --db "$D"

echo "=== actor concepts ==="
n=1
for spec in 'forge|Forge (Duet review leg)' 'cosmo|Cosmo (Super Intelligence)' 'ove|Ove (owner)'; do
  a=${spec%%|*}; name=${spec#*|}
  out=$("$H" probe --db "$D" --as system --file "$K/actor-$a.kip")
  echo "$out"
  check_id "C-$n" "$out" "$name"
  n=$((n + 1))
done

echo "=== bindings (class=self, assurance=verified) ==="
"$H" bind --db "$D" --principal forge --actor C-1
"$H" bind --db "$D" --principal cosmo --actor C-2
"$H" bind --db "$D" --principal ove   --actor C-3

echo "=== taxonomy classes ==="
out=$("$H" probe --db "$D" --as system --file "$K/classes.kip")
echo "$out"
check_classes_ordered "$out"

echo "=== draft predicates ==="
for p in must-satisfy classified-as has-gate-state runs-on lacks-capability; do
  "$H" probe --db "$D" --as system --file "$K/def-$p.kip"
done

echo "=== seed assertions (as forge) ==="
for i in 1 2 3 4; do
  case $i in
    1) f=seed-1-canonical-order;; 2) f=seed-2-branch-protection;;
    3) f=seed-3-avx2;; 4) f=seed-4-review-runners;;
  esac
  echo "-- $f --"
  "$H" probe --db "$D" --as forge --file "$K/$f.kip" --params "$K/seed-$i.params.json"
done
echo "=== PILOT RUN DONE ==="
}
run_pilot_body 2>&1 | tee "$LOG"
