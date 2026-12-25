#!/bin/bash
# Origin: wanda
# Forge x ICP W2 — Cognitive Nexus pilot bring-up, one clean pass.
# Idempotent by construction: wipes the pilot DB and rebuilds it.
# set -e/pipefail: any failed step (bootstrap, probe, bind, seed) aborts
# the run instead of being discarded by a pipe to head.
set -eu -o pipefail
# Paths resolve relative to this script/repo (fresh-clone reproducible);
# runtime state dirs keep $HOME defaults but are env-overridable.
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd -P)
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
# A file, since a directory counts as executable too.
[ -f "$H" ] && [ -x "$H" ] || { echo "ERROR: host binary not executable: $H (build nexus-host with cargo build --release --locked or set FORGE_NEXUS_HOST)" >&2; exit 1; }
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
# tee truncates the log, so only overwrite a file an earlier run wrote: path rules cannot
# tell a log from any other file under $HOME (an API key, a note).
LOG_HEADER="=== wipe + bootstrap ==="
if [ -s "$LOG" ] && [ "$(head -n 1 "$LOG")" != "$LOG_HEADER" ]; then
  echo "ERROR: refusing: FORGE_NEXUS_LOG=$LOG exists and is not a pilot run log; choose another path or remove it" >&2; exit 1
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
# Path rules cannot tell a pilot DB from any other folder, so only wipe one that is
# absent, empty, or marked by an earlier run.
MARKER=.forge-nexus-pilot-db
if [ -d "$D" ] && [ ! -f "$D/$MARKER" ]; then
  other=$(find "$D" -mindepth 1 -maxdepth 1 ! -name .anda-nexus-writer.lock -print -quit)
  if [ -n "$other" ]; then
    echo "ERROR: refusing to wipe $D: it is not empty and has no $MARKER marker. If it is a pilot DB, run: touch '$D/$MARKER'" >&2
    exit 1
  fi
fi
mkdir -p "$(dirname "$D")"

# Both locks are flock(2) locks on an fd: atomic, and the kernel drops them when the
# holder dies, so there is never a stale lock to reclaim. Neither file is unlinked,
# which would let a newcomer lock a different inode. The writer lock sits beside $D,
# keeps two run-pilot runs apart and is held to the end.
command -v flock >/dev/null 2>&1 || { echo "ERROR: flock is required to lock the pilot DB" >&2; exit 1; }
WRITER_LOCKFILE="$(dirname "$D")/.forge-nexus-host-writer.lock"
exec {WRITER_LOCK_FD}>>"$WRITER_LOCKFILE"
if ! flock -n "$WRITER_LOCK_FD"; then
  echo "ERROR: writer lock $WRITER_LOCKFILE is held: another run-pilot run is active; stop it first" >&2
  exit 1
fi
# Open (truncate) the log only now, after the writer lock: opening it earlier let a run
# refused for a lock conflict destroy the active run's log.
mkdir -p "$(dirname "$LOG")"
# No `exec > >(tee ...)`: process-substitution tee is async and can lose the tail at
# exit. The body runs as run_pilot_body piped to tee below.

# Binds and seed params hardcode C-1..C-8 by creation order, so each probe must have created
# exactly those. The proof is the reply's own "handles" object (an echoed pair elsewhere in
# the output proves nothing), the created concept's exact name paired with that id in one
# JSON object, and -- for classes -- the handle pairs in creation order with no other
# C-<n> token first. All matching is literal string comparison in awk (index/substr/==),
# never regex interpolation of a handle, id, or name.
probe_check() {
  PILOT_MODE="$1" PILOT_HANDLE="$2" PILOT_ID="$3" PILOT_NAME="$4" PILOT_OUT="$5" awk '
    function is_digit(ch) { return (ch >= "0" && ch <= "9") }
    function skip_ws(s, p,   ch) {
      while (p <= length(s)) {
        ch = substr(s, p, 1)
        if (ch == " " || ch == "\t" || ch == "\n" || ch == "\r") p++
        else break
      }
      return p
    }
    function parse_string(s, p,   out, ch, nxt) {
      out = ""; STR_OK = 0; SP = p
      if (substr(s, p, 1) != "\"") return ""
      p++
      while (p <= length(s)) {
        ch = substr(s, p, 1)
        if (ch == "\\") {
          nxt = substr(s, p + 1, 1)
          if (nxt == "n") out = out "\n"
          else if (nxt == "t") out = out "\t"
          else if (nxt == "r") out = out "\r"
          else if (nxt == "u") { out = out substr(s, p + 2, 4); p += 4 }
          else out = out nxt
          p += 2
        } else if (ch == "\"") {
          SP = p + 1; STR_OK = 1; return out
        } else {
          out = out ch; p++
        }
      }
      SP = p
      return ""
    }
    function collect_handles(s,   pos, idx, p, q, depth, instr, esc, ch, i, ok, start) {
      handles_count = 0; pos = 1
      while (pos <= length(s)) {
        idx = index(substr(s, pos), "\"handles\"")
        if (idx == 0) break
        p = pos + idx - 1
        q = parse_string(s, p)
        if (STR_OK && q == "handles") {
          p = skip_ws(s, SP)
          if (substr(s, p, 1) == ":") {
            p = skip_ws(s, p + 1)
            if (substr(s, p, 1) == "{") {
              start = p; depth = 0; instr = 0; esc = 0; ok = 0
              for (i = p; i <= length(s); i++) {
                ch = substr(s, i, 1)
                if (instr) {
                  if (esc) esc = 0
                  else if (ch == "\\") esc = 1
                  else if (ch == "\"") instr = 0
                } else if (ch == "\"") instr = 1
                else if (ch == "{") depth++
                else if (ch == "}") {
                  depth--
                  if (depth == 0) {
                    handles_count++
                    handles_sec[handles_count] = substr(s, start, i - start + 1)
                    pos = i + 1; ok = 1; break
                  }
                }
              }
              if (ok) continue
              break
            }
          }
        }
        pos = p + 1
      }
    }
    function parse_entries(sec,   p, ch, k, v) {
      nent = 0
      p = skip_ws(sec, 1)
      if (substr(sec, p, 1) != "{") return 0
      p++
      p = skip_ws(sec, p)
      if (substr(sec, p, 1) == "}") return 1
      while (p <= length(sec)) {
        k = parse_string(sec, p)
        if (!STR_OK) return 0
        p = skip_ws(sec, SP)
        if (substr(sec, p, 1) != ":") return 0
        p = skip_ws(sec, p + 1)
        v = parse_string(sec, p)
        if (!STR_OK) return 0
        nent++
        ekey[nent] = k
        eval_[nent] = v
        p = skip_ws(sec, SP)
        ch = substr(sec, p, 1)
        if (ch == ",") { p++; continue }
        if (ch == "}") return 1
        return 0
      }
      return 0
    }
    function scan_pair_conflicts(s,   i, ch, k, j, m, v) {
      conflict = 0; i = 1
      while (i <= length(s)) {
        ch = substr(s, i, 1)
        if (ch != "\"") { i++; continue }
        k = parse_string(s, i)
        if (!STR_OK) break
        i = SP
        j = skip_ws(s, i)
        if (substr(s, j, 1) != ":") continue
        m = skip_ws(s, j + 1)
        if (substr(s, m, 1) != "\"") continue
        v = parse_string(s, m)
        if (!STR_OK) break
        i = SP
        if (MODE == "classes") {
          if ((k == "c1" && v != "C-4") || (k == "c2" && v != "C-5") || (k == "c3" && v != "C-6") || (k == "c4" && v != "C-7") || (k == "c5" && v != "C-8")) conflict = 1
        } else if (k == want_handle && v != want_id) conflict = 1
      }
    }
    function scan_ctokens(s,   i, ch, tok, okd, j) {
      ct_list = ","; ct_count = 0; i = 1
      while (i <= length(s)) {
        ch = substr(s, i, 1)
        if (ch != "\"") { i++; continue }
        tok = parse_string(s, i)
        if (!STR_OK) break
        i = SP
        if (substr(tok, 1, 2) == "C-" && length(tok) > 2) {
          okd = 1
          for (j = 3; j <= length(tok); j++) if (!is_digit(substr(tok, j, 1))) { okd = 0; break }
          if (okd && index(ct_list, "," tok ",") == 0) {
            ct_list = ct_list tok ","
            ct_count++
            ct_at[ct_count] = tok
          }
        }
      }
    }
    function eval_segment(seg,   cur, idx, start, j, digits, tok, nlist, list) {
      if (index(seg, "\"" want_name "\"") == 0) return
      list = ","; nlist = 0; cur = 1
      while (cur <= length(seg)) {
        idx = index(substr(seg, cur), "\"C-")
        if (idx == 0) break
        start = cur + idx - 1
        j = start + 3; digits = ""
        while (j <= length(seg) && is_digit(substr(seg, j, 1))) { digits = digits substr(seg, j, 1); j++ }
        if (digits != "" && substr(seg, j, 1) == "\"") {
          tok = "C-" digits
          if (index(list, "," tok ",") == 0) { list = list tok ","; nlist++ }
        }
        cur = start + 3
      }
      if (nlist == 1 && index(list, "," want_id ",") > 0) paired = 1
      if (nlist == 1 && index(list, "," want_id ",") == 0) seg_conflict = 1
    }
    function scan_segments(s,   i, ch, instr, esc, open) {
      paired = 0; seg_conflict = 0; sp = 0; instr = 0; esc = 0
      for (i = 1; i <= length(s); i++) {
        ch = substr(s, i, 1)
        if (instr) {
          if (esc) esc = 0
          else if (ch == "\\") esc = 1
          else if (ch == "\"") instr = 0
        } else if (ch == "\"") instr = 1
        else if (ch == "{") { sp++; stack[sp] = i }
        else if (ch == "}") {
          if (sp > 0) {
            open = stack[sp]; sp--
            eval_segment(substr(s, open, i - open + 1))
          }
        }
      }
    }
    BEGIN {
      s = ENVIRON["PILOT_OUT"]
      MODE = ENVIRON["PILOT_MODE"]
      want_handle = ENVIRON["PILOT_HANDLE"]
      want_id = ENVIRON["PILOT_ID"]
      want_name = ENVIRON["PILOT_NAME"]
      collect_handles(s)
      if (handles_count != 1) exit 1
      if (!parse_entries(handles_sec[1])) exit 1
      if (MODE == "classes") {
        if (nent != 5) exit 1
        if (ekey[1] != "c1" || eval_[1] != "C-4") exit 1
        if (ekey[2] != "c2" || eval_[2] != "C-5") exit 1
        if (ekey[3] != "c3" || eval_[3] != "C-6") exit 1
        if (ekey[4] != "c4" || eval_[4] != "C-7") exit 1
        if (ekey[5] != "c5" || eval_[5] != "C-8") exit 1
        scan_pair_conflicts(s)
        if (conflict) exit 1
        scan_ctokens(s)
        if (ct_count < 5) exit 1
        if (ct_at[1] != "C-4" || ct_at[2] != "C-5" || ct_at[3] != "C-6" || ct_at[4] != "C-7" || ct_at[5] != "C-8") exit 1
        exit 0
      }
      found = 0
      for (i = 1; i <= nent; i++) {
        if (ekey[i] == want_handle) {
          found++
          if (eval_[i] != want_id) exit 1
        }
      }
      if (found != 1) exit 1
      scan_pair_conflicts(s)
      if (conflict) exit 1
      scan_segments(s)
      if (seg_conflict || !paired) exit 1
      exit 0
    }
  ' </dev/null
}
check_handle() {
  if ! probe_check handle "$1" "$2" "${4:-}" "$3"; then
    echo "ERROR: expected ?$1 to be $2 (concept \"${4:-}\") in probe output handles, got: $3" >&2; exit 1
  fi
}
check_classes() {
  if ! probe_check classes "" "" "" "$1"; then
    echo "ERROR: expected classes probe to create C-4..C-8 in order as c1..c5 in probe output handles, got: $1" >&2; exit 1
  fi
}

run_pilot_body() {
echo "$LOG_HEADER"
mkdir -p "$D"
# The pilot server holds an OS lock on this file while it runs (and forge-nexus-host
# takes the same one), so holding it across the wipe keeps both out.
exec {SERVER_LOCK_FD}>>"$D/.anda-nexus-writer.lock"
if ! flock -n "$SERVER_LOCK_FD"; then
  echo "ERROR: $D/.anda-nexus-writer.lock is held: the pilot server appears to be running; stop it first" >&2
  exit 1
fi
find "$D" -mindepth 1 -maxdepth 1 ! -name .anda-nexus-writer.lock ! -name "$MARKER" -exec rm -rf -- {} +
: > "$D/$MARKER"
# Released so bootstrap can take it; a server winning that instant makes bootstrap fail closed.
exec {SERVER_LOCK_FD}>&-
"$H" bootstrap --db "$D"

echo "=== actor concepts ==="
for a in forge cosmo ove; do
  case $a in
    forge) want_id=C-1; want_name='Forge (Duet review leg)' ;;
    cosmo) want_id=C-2; want_name='Cosmo (Super Intelligence)' ;;
    ove)   want_id=C-3; want_name='Ove (owner)' ;;
  esac
  out=$("$H" probe --db "$D" --as system --file "$K/actor-$a.kip")
  echo "$out"
  check_handle "$a" "$want_id" "$out" "$want_name"
done

echo "=== bindings (class=self, assurance=verified) ==="
"$H" bind --db "$D" --principal forge --actor C-1
"$H" bind --db "$D" --principal cosmo --actor C-2
"$H" bind --db "$D" --principal ove   --actor C-3

echo "=== taxonomy classes ==="
out=$("$H" probe --db "$D" --as system --file "$K/classes.kip")
echo "$out"
check_classes "$out"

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
