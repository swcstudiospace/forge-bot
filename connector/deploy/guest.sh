#!/usr/bin/env bash
# Origin: wanda
# The connector's guest (connector/README.md): the Nomad volume, namespace, job, token and
# certificate with which the bridge runs the `work` tools in a guest that has the work tree at /work.
# It builds on what deploy/guests/install.sh set up. connector/deploy/install.sh runs it.
#
#   sudo guest.sh --tree DIR --user NAME [--kernel linux|asterinas]   set up, or bring up to date
#   sudo guest.sh --remove                                           take it out again
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
state=/etc/wanda
etc=/etc/wanda-bridge
config=/etc/nomad.d/wanda-connector.hcl
management=$state/nomad-management.token
ca=$state/tls/nomad-agent-ca.pem
# The name of the namespace, the job, the ACL policy and the token.
name=wanda-connector
volume=wanda-connector-tree

die() {
  echo "guest.sh: $*" >&2
  exit 1
}

usage="usage: guest.sh --tree DIR --user NAME [--kernel linux|asterinas] | guest.sh --remove"
[[ $EUID -eq 0 ]] || die "run it with sudo"
tree="" user="" kernel=linux remove=no
while (($#)); do
  case "$1" in
  --tree) tree="${2:?}" && shift 2 ;;
  --user) user="${2:?}" && shift 2 ;;
  --kernel) kernel="${2:?}" && shift 2 ;;
  --remove) remove=yes && shift ;;
  *) die "$usage" ;;
  esac
done

# Nomad as root reaches it: with the guests' client certificate and first token.
connect() {
  export NOMAD_ADDR=https://127.0.0.1:4646 NOMAD_CACERT=$ca
  export NOMAD_CLIENT_CERT=$state/tls/global-cli-nomad.pem NOMAD_CLIENT_KEY=$state/tls/global-cli-nomad-key.pem
  NOMAD_TOKEN=$(cat "$management")
  export NOMAD_TOKEN
}
api() { curl -fsS --cacert "$NOMAD_CACERT" --cert "$NOMAD_CLIENT_CERT" --key "$NOMAD_CLIENT_KEY" "$@"; }
# The token reaches curl through a pipe: every account can read a process's arguments.
asked() { api -H @<(printf 'X-Nomad-Token: %s\n' "$NOMAD_TOKEN") "$@"; }
led() { [[ $(api "$NOMAD_ADDR/v1/status/leader" 2>/dev/null || true) == *4647* ]]; } # its RPC port
wait_leader() {
  for _ in $(seq 150); do
    ! led || break
    sleep 0.2
  done
  led || die "Nomad has no leader. See journalctl -u wanda-nomad"
}

# Every job in the namespace, the dispatched ones before the one they come from.
purge_jobs() {
  local jobs job
  jobs=$(asked "$NOMAD_ADDR/v1/jobs?namespace=$name" |
    python3 -I -c 'import json,sys;print("\n".join(sorted((j["ID"] for j in json.load(sys.stdin)),reverse=True)))')
  for job in $jobs; do
    nomad job stop -namespace "$name" -purge -detach -yes "$job" >/dev/null
  done
}

delete_tokens() {
  local accessors accessor
  accessors=$(nomad acl token list -json |
    python3 -I -c 'import json,sys;print("\n".join(t["AccessorID"] for t in json.load(sys.stdin) if t["Name"]==sys.argv[1]))' "$name")
  for accessor in $accessors; do
    nomad acl token delete "$accessor" >/dev/null
  done
}

# Nomad does not start while a volume's folder is gone, and then nothing here could reach it: the
# volume of a tree that went away is taken out of its configuration first.
forget_gone_tree() {
  local path
  [[ -f $config ]] || return 0
  path=$(sed -n 's/^ *path *= *"\(.*\)"$/\1/p' "$config")
  [[ -n $path && ! -d $path ]] || return 0
  rm -f "$config"
  if [[ -f /etc/systemd/system/wanda-nomad.service ]]; then
    systemctl reset-failed wanda-nomad 2>/dev/null || true
    systemctl restart wanda-nomad
  fi
}

remove() {
  # Where the guests are taken out, what Nomad held of the connector's went with them.
  if [[ -f /etc/systemd/system/wanda-nomad.service && -s $management ]]; then
    systemctl start wanda-nomad
    connect
    wait_leader
    local allocations allocation
    allocations=$(asked "$NOMAD_ADDR/v1/allocations?namespace=$name" |
      python3 -I -c 'import json,sys;print("\n".join(a["ID"] for a in json.load(sys.stdin)))')
    purge_jobs
    delete_tokens
    ! nomad acl policy info "$name" >/dev/null 2>&1 || nomad acl policy delete "$name"
    if nomad namespace status "$name" >/dev/null 2>&1; then
      # Nomad refuses while a guest of a purged job is still ending.
      for _ in $(seq 300); do
        ! nomad namespace delete "$name" >/dev/null 2>&1 || break
        sleep 0.2
      done
      ! nomad namespace status "$name" >/dev/null 2>&1 || nomad namespace delete "$name"
    fi
    # Their containers have ended. The restart below would cut short Nomad's own removing of them.
    for allocation in $allocations; do
      docker rm -f "guest-$allocation" >/dev/null 2>&1 || true
    done
  fi
  if [[ -f $config ]]; then
    rm -f "$config"
    systemctl try-restart wanda-nomad
  fi
  rm -rf "$etc/guests.env" "$etc/guests.env.new" "$etc/tls"
  # The owner's policy.json stays.
  rmdir "$etc" 2>/dev/null || true
}

forget_gone_tree

if [[ $remove == yes ]]; then
  [[ -z $tree$user ]] || die "$usage"
  remove
  exit 0
fi

[[ -n $tree && -n $user ]] || die "$usage"
[[ $kernel == linux || $kernel == asterinas ]] || die "--kernel must be linux or asterinas"

guests_installed() {
  local file
  for file in "$state/guest-image" "$management" "$ca" "$state/tls/nomad-agent-ca-key.pem" \
    "$state/tls/global-cli-nomad.pem" "$state/tls/global-cli-nomad-key.pem"; do
    [[ -s $file ]] || return 1
  done
  systemctl is-active --quiet wanda-nomad &&
    [[ $(systemctl show -p ExecStart --value wanda-nomad) == *" -config /etc/nomad.d ;"* ]]
}
guests_installed || die "install Wanda's guests first: sudo deploy/guests/install.sh"
[[ $tree =~ ^/[A-Za-z0-9_./-]+$ && -d $tree ]] ||
  die "--tree must be a directory, given from /, of letters, digits, _ . - and / only"
uid=$(id -u "$user" 2>/dev/null) || die "there is no user $user"
[[ $uid -ne 0 ]] || die "the tools may not run as root"
gid=$(id -g "$user")
connect
wait_leader

# Whether the node has told of the volume.
shown() { [[ $(nomad node status -self -verbose 2>/dev/null || true) == *"$volume"* ]]; }
printf '# Origin: wanda\n# The work tree of the connector'\''s guest (connector/deploy/guest.sh).\nclient {\n  host_volume "%s" {\n    path      = "%s"\n    read_only = false\n  }\n}\n' \
  "$volume" "$tree" >"$config.new"
chmod 0644 "$config.new"
if cmp -s "$config.new" "$config" && shown; then
  rm -f "$config.new"
else
  mv "$config.new" "$config"
  systemctl restart wanda-nomad
  wait_leader
  for _ in $(seq 150); do
    ! shown || break
    sleep 0.2
  done
  shown || die "Nomad does not offer the work tree. See journalctl -u wanda-nomad"
fi

nomad namespace apply -description "The Wanda connector's guest" "$name"
nomad acl policy apply -description "What the Wanda connector's bridge can do" "$name" - <<HCL
namespace "$name" {
  capabilities = ["list-jobs", "read-job", "dispatch-job", "alloc-exec"]
}
HCL
# A guest of an earlier tree, image or user goes, so that the next one has what is given now.
purge_jobs
nomad job run -detach -var "image=$(cat "$state/guest-image")" -var "user=$uid:$gid" \
  "$here/wanda-connector-guest.nomad.hcl"

# The bridge's own credentials: the authority's certificate, a client certificate of its own, whose
# key is its user's to read, and a token that can do what the policy says.
install -d -m 0755 "$etc" "$etc/tls"
install -m 0644 "$ca" "$etc/tls/ca.pem"
# A certificate that is missing, ends within 90 days or is of an earlier authority is made again.
if [[ ! -s $etc/tls/client-key.pem ]] ||
  ! openssl x509 -noout -checkend $((90 * 86400)) -in "$etc/tls/client.pem" >/dev/null 2>&1 ||
  ! openssl verify -CAfile "$ca" "$etc/tls/client.pem" >/dev/null 2>&1; then
  fresh=$(mktemp -d "$etc/tls/new.XXXXXX")
  (cd "$fresh" && nomad tls cert create -cli -days 825 -ca="$ca" -key="$state/tls/nomad-agent-ca-key.pem")
  mv "$fresh/global-cli-nomad.pem" "$etc/tls/client.pem"
  mv "$fresh/global-cli-nomad-key.pem" "$etc/tls/client-key.pem"
  rm -rf "$fresh"
fi
chmod 0644 "$etc/tls/client.pem"
chown "$user" "$etc/tls/client-key.pem"
chmod 0400 "$etc/tls/client-key.pem"
token=
[[ ! -s $etc/guests.env ]] || token=$(sed -n 's/^WANDA_NOMAD_TOKEN=//p' "$etc/guests.env")
# A token that Nomad no longer takes is replaced.
[[ -z $token ]] || NOMAD_TOKEN=$token asked "$NOMAD_ADDR/v1/acl/token/self" >/dev/null 2>&1 || token=
if [[ -z $token ]]; then
  delete_tokens
  token=$(nomad acl token create -name="$name" -policy="$name" -json |
    python3 -I -c 'import json,sys;print(json.load(sys.stdin)["SecretID"])')
fi
(
  umask 077
  printf 'WANDA_NOMAD_%s\n' "ADDR=$NOMAD_ADDR" "TOKEN=$token" "CACERT=$etc/tls/ca.pem" \
    "CLIENT_CERT=$etc/tls/client.pem" "CLIENT_KEY=$etc/tls/client-key.pem" >"$etc/guests.env.new"
)
mv "$etc/guests.env.new" "$etc/guests.env"

# One guest, asked for and entered as the bridge will: with its token and certificate.
manager=$NOMAD_TOKEN
export NOMAD_TOKEN=$token NOMAD_CACERT=$etc/tls/ca.pem
export NOMAD_CLIENT_CERT=$etc/tls/client.pem NOMAD_CLIENT_KEY=$etc/tls/client-key.pem
key=check-$RANDOM$RANDOM
job=$(asked -X POST "$NOMAD_ADDR/v1/job/$name/dispatch?namespace=$name" \
  -d "{\"Meta\":{\"session\":\"$key\",\"kernel\":\"$kernel\"},\"IdPrefixTemplate\":\"$key\"}" |
  python3 -I -c 'import json,sys;print(json.load(sys.stdin)["DispatchedJobID"])')
purge_check() { NOMAD_TOKEN=$manager nomad job stop -namespace "$name" -purge -detach -yes "$job" >/dev/null; }
trap purge_check EXIT
allocation=
for _ in $(seq 300); do
  allocation=$(asked "$NOMAD_ADDR/v1/job/${job//\//%2F}/allocations?namespace=$name" |
    python3 -I -c 'import json,sys;print(next((a["ID"] for a in json.load(sys.stdin) if a["ClientStatus"]=="running"),""))')
  [[ -z $allocation ]] || break
  sleep 0.2
done
[[ -n $allocation ]] || {
  NOMAD_TOKEN=$manager nomad job status -namespace "$name" "$job"
  die "no $kernel guest started"
}
inside() { timeout 60 nomad alloc exec -namespace "$name" -i=false -t=false -task guest "$allocation" "$@"; }
# The guest says what is wrong with its exit status: nomad alloc exec can cut the last of its output.
# It must run as the user, write the tree, and have the loopback interface and nothing else.
# Asked with ip: the Asterinas guest has no /proc/net to read.
status=0
inside sh -c '
  uname -srm
  [ "$(id -u)" = "$1" ] || exit 11
  made=$(mktemp /work/.wanda-check.XXXXXX) && rm "$made" || exit 12
  [ "$(/sbin/ip -o link | cut -d: -f2 | tr -d " ")" = lo ] || exit 13
' sh "$uid" || status=$?
case $status in
0) ;;
11) die "the guest does not run as $user" ;;
12) die "$user cannot write $tree from the guest" ;;
13) die "the guest has a network interface besides loopback" ;;
*) die "the $kernel guest could not be checked (status $status)" ;;
esac
