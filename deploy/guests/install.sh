#!/usr/bin/env bash
# Origin: wanda
# Sets this machine up to run Wanda's guests: Kata (Asterinas and Linux guest kernels) as two Docker
# runtimes, and a single-node Nomad that listens on this machine only (docs/GUESTS.md).
#
#   sudo deploy/guests/install.sh              install, or bring an earlier install up to date
#   sudo deploy/guests/install.sh --uninstall  take it out again; the guests' work trees are kept
#
# It does not restart Docker (it reloads it), so running containers keep running. It refuses a
# machine where Nomad or Kata were set up by something else. It runs as root and builds what is in
# this checkout, so run it only from a checkout you trust.
set -euo pipefail

nomad_version=2.1.1
nomad_sha256=073084f7690fdaea756ff1eff8b669b25c3a6c17778f19ae0c47606973ed3f39
kata_release=3.28.0-20261222-asterinas
kata_tarball=kata-static-3.28.0-asterinas-amd64.tar.zst
kata_sha256=80fe1712b4dfe5cc7505c683ee299925c28ef4e606d30e5f9a0ff1ddc5058a13

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)
cache=/var/cache/wanda-guests
state=/etc/wanda
# What this script made. Anything else at one of those places is left alone, and the install stops.
owned=$state/guests.owned
data=/var/lib/wanda-nomad
config=/etc/nomad.d/wanda.hcl
# All work trees together, so that a guest that fills its own cannot fill the machine. The image goes
# on the data disk where there is one.
work_dir=${WANDA_WORK_DIR:-/var/lib/wanda-guests}
[[ -n ${WANDA_WORK_DIR:-} || ! -d /data ]] || work_dir=/data/wanda-guests
work_image=$work_dir/work.img
work_size=${WANDA_WORK_SIZE:-100G}
work_unit=var-lib-wanda\\x2dnomad-alloc.mount
unit=/etc/systemd/system/wanda-nomad.service
daemon=/etc/docker/daemon.json
log=/var/log/wanda-guests-install.log
kernels=(asterinas linux)
# A guest's memory limit in MB, as wanda-guest.nomad.hcl sets it.
guest_memory=2048
tls=$state/tls
ca=$tls/nomad-agent-ca.pem
management=$state/nomad-management.token

die() {
  echo "install: $*" >&2; exit 1
}
step() { echo "== $*"; }

[[ $EUID -eq 0 ]] || die "run it with sudo"
owner=${SUDO_USER:-}
[[ -n $owner && $owner != root ]] || die "run it with sudo from the account that runs Wanda's host"

install -m 0644 /dev/null "$log"
exec > >(tee -a "$log") 2>&1

# Docker's configuration with the two runtimes added or taken out, or with an empty list of runtimes
# taken out; it is checked before it is used.
daemon_rewrite() { # daemon_rewrite add|remove|tidy
  local next # the new configuration, written beside the old one
  install -d -m 0755 "$(dirname "$daemon")"
  # Beside the file it replaces, so that the change is one rename: Docker never reads half of it.
  next=$(mktemp "$daemon.XXXXXX")
  python3 -I - "$1" "$daemon" "$next" <<'PY' || {
import json, os, sys
action, path, out = sys.argv[1:]
config = json.load(open(path)) if os.path.exists(path) and os.path.getsize(path) else {}
runtimes = config.get("runtimes", {})
for kernel in ("asterinas", "linux"):
    name, wanted = f"kata-{kernel}", {"runtimeType": f"io.containerd.kata-{kernel}.v2"}
    if action == "add":
        if runtimes.get(name, wanted) != wanted:
            sys.exit(f"{path} already has another runtime named {name}")
        runtimes[name] = wanted
    elif action == "remove" and runtimes.get(name) == wanted:  # only a runtime that is ours is removed
        del runtimes[name]
# Docker keeps the runtimes it has unless the file names others: after a removal the list stays, also
# when empty, until Docker has read it.
if runtimes or action == "remove":
    config["runtimes"] = runtimes
else:
    config.pop("runtimes", None)
with open(out, "w") as file:
    json.dump(config, file, indent=2)
    file.write("\n")
PY
    rm -f "$next"
    exit 1
  }
  dockerd --validate --config-file="$next" >/dev/null ||
    {
      rm -f "$next"
      die "Docker would refuse the new $daemon; nothing changed"
    }
  if [[ -f $daemon && ! -f $daemon.before-wanda ]]; then cp -p "$daemon" "$daemon.before-wanda"; fi
  # Who could read the old file can read the new one, and no one else.
  if [[ -f $daemon ]]; then chmod --reference="$daemon" "$next"; else chmod 0644 "$next"; fi
  sync "$next"
  mv "$next" "$daemon"
}

listed_runtimes() { docker info --format '{{range $name, $_ := .Runtimes}}{{$name}} {{end}}'; }

docker_runtimes() { # docker_runtimes add|remove
  daemon_rewrite "$1"
  systemctl reload docker || {
    daemon_rewrite tidy # no empty list is left behind
    die "Docker did not reload its configuration"
  }
  [[ $1 == remove ]] || return 0
  for _ in $(seq 50); do # Docker reads it in its own time
    [[ $(listed_runtimes) == *kata-linux* ]] || break
    sleep 0.2
  done
  [[ $(listed_runtimes) != *kata-linux* ]] || echo "install: Docker lists Wanda's runtimes until it restarts" >&2
  daemon_rewrite tidy
}

# claim PATH...: takes places that are free or this script's already, and remembers them. It takes all
# or none: what --uninstall removes is what is listed, so a refusal must leave nothing listed.
claim() {
  local path free=()
  for path; do
    ! grep -qxF "$path" "$owned" 2>/dev/null || continue
    # A folder that holds nothing is nobody's: taking an earlier install out can leave one.
    [[ ! -e $path ]] || [[ -d $path && -z $(ls -A "$path") ]] ||
      die "$path exists and this script did not put it there"
    free+=("$path")
  done
  [[ ${#free[@]} -eq 0 ]] || printf '%s\n' "${free[@]}" >>"$owned"
}

uninstall() {
  [[ -f $owned ]] || die "there is no install of this script to take out"
  [[ ! -e /etc/nomad.d/wanda-connector.hcl ]] ||
    die "the connector runs its commands in these guests: take it out first (connector/README.md)"
  work_image=$(cat "$state/work-image" 2>/dev/null || echo "$work_image")
  step "stopping Nomad and its guests"
  systemctl disable --now wanda-nomad 2>/dev/null || true
  for id in $(docker ps -aq --filter name=guest-); do
    case $(docker inspect -f '{{.HostConfig.Runtime}}' "$id") in kata-*) docker rm -f "$id" >/dev/null ;; esac
  done # no container is left that uses a guest image
  docker images -q wanda-guest | sort -u | xargs -r docker rmi -f >/dev/null
  step "removing the runtimes, Nomad and Kata"
  docker_runtimes remove
  # Docker's configuration goes only if this script made the file and nothing else is left in it.
  if grep -qxF "$daemon" "$owned" && [[ -f $daemon ]] &&
    python3 -I -c 'import json,sys;sys.exit(json.load(open(sys.argv[1]))!={})' "$daemon"; then
    rm -f "$daemon"
  fi
  rm -f "$unit" "$config" /usr/local/bin/nomad
  rmdir /etc/nomad.d 2>/dev/null || true
  for kernel in "${kernels[@]}"; do
    rm -f "/usr/local/bin/containerd-shim-kata-$kernel-v2" "/etc/kata-containers/wanda-$kernel.toml"
  done
  rmdir /etc/kata-containers 2>/dev/null || true
  # Kata leaves its folders behind, empty.
  find /run/kata-containers -depth -type d -empty -delete 2>/dev/null || true
  systemctl daemon-reload
  systemctl reset-failed wanda-nomad.service 2>/dev/null || true # Nomad ends with a failure when stopped
  # What Nomad mounted under its guests' folders goes first, then the work trees' own filesystem.
  findmnt -rn -o TARGET | { grep "^$data/alloc/" || true; } | sort -r | while read -r at; do umount "$at"; done
  systemctl disable --now "$work_unit" 2>/dev/null || true
  rm -f "/etc/systemd/system/$work_unit"
  systemctl daemon-reload
  ! mountpoint -q "$data/alloc" || die "$data/alloc is still in use; nothing under $data was removed"
  # Nomad's own state goes, since its access control belongs to the tokens being removed here.
  rm -rf "$data" /opt/kata "$state" "$cache"
  rm -f "$daemon.before-wanda" "$log"
  echo "Taken out. The work trees are still in $work_image; remove it when you like."
}

if [[ ${1:-} == --uninstall ]]; then
  uninstall
  exit 0
fi
[[ $# -eq 0 ]] || die "usage: install.sh [--uninstall]"

step "checking this machine"
[[ $(uname -m) == x86_64 ]] || die "only x86_64"
[[ -c /dev/kvm ]] || die "/dev/kvm is missing"
for tool in docker dockerd curl python3 zstd unzip systemctl; do
  command -v "$tool" >/dev/null || die "$tool is missing"
done
[[ -x /usr/bin/qemu-system-x86_64 ]] || die "install qemu-system-x86 first"
systemctl is-active --quiet docker || die "Docker is not running"
! command -v nomad >/dev/null || [[ $(command -v nomad) == /usr/local/bin/nomad ]] ||
  die "a Nomad that this script did not install is at $(command -v nomad)"
[[ -z $(systemctl list-unit-files --no-legend 'nomad*') ]] || die "a Nomad service exists"
systemctl is-active --quiet wanda-nomad ||
  [[ -z $(ss -Hltn 'sport >= :4646 and sport <= :4648') ]] || die "something listens on ports 4646 to 4648"
[[ -f $owned || ! -e $state || -z $(ls -A "$state") ]] || die "$state exists and this script did not put it there"
install -d -m 0755 "$state"
# Every place is taken before any is written, so that a refusal leaves the machine as it was.
places=(/usr/local/bin/nomad /opt/kata /etc/nomad.d "$unit" "/etc/systemd/system/$work_unit" "$data")
for kernel in "${kernels[@]}"; do
  places+=("/usr/local/bin/containerd-shim-kata-$kernel-v2" "/etc/kata-containers/wanda-$kernel.toml")
done
[[ -e $daemon ]] || places+=("$daemon")
claim "${places[@]}"
install -d -m 0755 "$cache"

fetch() { # fetch FILE SHA256 URL
  if ! echo "$2  $cache/$1" | sha256sum -c --quiet >/dev/null 2>&1; then
    curl -fsSL --retry 3 -o "$cache/$1" "$3"
    echo "$2  $cache/$1" | sha256sum -c --quiet || die "$1 does not match its pinned digest"
  fi
}

step "Nomad $nomad_version"
fetch "nomad_$nomad_version.zip" "$nomad_sha256" \
  "https://releases.hashicorp.com/nomad/$nomad_version/nomad_${nomad_version}_linux_amd64.zip"
unzip -o -q "$cache/nomad_$nomad_version.zip" nomad -d "$cache"
install -m 0755 "$cache/nomad" /usr/local/bin/nomad
# What a failed download leaves is still listed as ours, for --uninstall or the next run.
step "Kata $kata_release"
if [[ $(cat /opt/kata/.wanda-release 2>/dev/null || true) != "$kata_release" ]]; then
  fetch "$kata_tarball" "$kata_sha256" \
    "https://github.com/asterinas/kata-containers/releases/download/$kata_release/$kata_tarball"
  rm -rf /opt/kata
  tar --zstd --no-same-owner -xf "$cache/$kata_tarball" -C / ./opt/kata
  echo "$kata_release" >/opt/kata/.wanda-release
fi
install -d -m 0755 /etc/kata-containers
for kernel in "${kernels[@]}"; do
  source=$kernel
  [[ $kernel != linux ]] || source=qemu # Kata names its Linux configuration after the hypervisor
  # A machine is its base size and the guest's memory limit. The Asterinas guest is told of no limit
  # (below), so its machine is that size from the start.
  machine=512
  [[ $kernel != asterinas ]] || machine=$((machine + guest_memory))
  # The release names the host's virtiofsd; use the one it ships. The machine is sized once, when it
  # starts, since adding memory to a running one is not something both kernels can be counted on for.
  sed -e 's#^virtio_fs_daemon = .*#virtio_fs_daemon = "/opt/kata/libexec/virtiofsd"#' \
    -e 's#^valid_virtio_fs_daemon_paths = .*#valid_virtio_fs_daemon_paths = ["/opt/kata/libexec/virtiofsd"]#' \
    -e 's#^static_sandbox_resource_mgmt = .*#static_sandbox_resource_mgmt = true#' \
    -e "s#^default_memory = .*#default_memory = $machine#" \
    "/opt/kata/share/defaults/kata-containers/configuration-$source.toml" >"/etc/kata-containers/wanda-$kernel.toml"
  {
    printf '#!/bin/sh\n# Origin: wanda\n'
    [[ $kernel != asterinas ]] || cat <<'SHIM'
# Asterinas fails a write to memory.max (EIO), so a guest with a memory limit does not start. containerd
# starts this in the container's bundle: the limit is taken out of it, and the machine's size is the limit.
for last; do :; done
if [ "$last" = start ]; then
  # Written beside it and renamed, so that a write that fails leaves the description whole.
  /usr/bin/python3 -I -c '
import json, os
with open("config.json") as file:
    spec = json.load(file)
    mode = os.fstat(file.fileno()).st_mode & 0o777
spec.get("linux", {}).get("resources", {}).pop("memory", None)  # no limit, as said above
with open("config.json.wanda", "w") as file:
    json.dump(spec, file)
os.chmod("config.json.wanda", mode)
os.replace("config.json.wanda", "config.json")
' || exit 1
fi
SHIM
    printf 'KATA_CONF_FILE=/etc/kata-containers/wanda-%s.toml exec /opt/kata/bin/containerd-shim-kata-v2 "$@"\n' "$kernel"
  } >"/usr/local/bin/containerd-shim-kata-$kernel-v2"
  chmod 0755 "/usr/local/bin/containerd-shim-kata-$kernel-v2"
done

step "Docker runtimes"
running=$(docker ps -q | wc -l)
docker_runtimes add
for _ in $(seq 50); do
  [[ $(listed_runtimes) != *kata-linux* ]] || break
  sleep 0.2
done
[[ $(docker ps -q | wc -l) -ge $running ]] || die "a running container stopped; look before going on"

step "the guest image"
built=$(docker build -q -f "$here/Dockerfile" "$repo")
# A tag that names these contents: a guest that is started again keeps the image it was made with.
image=wanda-guest:${built#sha256:}
docker tag "$built" "$image"
echo "$image" >"$state/guest-image" # for the connector's guest (connector/deploy/guest.sh)
for kernel in "${kernels[@]}"; do
  # With a memory limit, as Nomad starts one.
  timeout 180 docker run --rm --network none --memory "${guest_memory}m" --runtime "kata-$kernel" "$image" uname -srm ||
    die "Docker cannot start a $kernel guest; see journalctl -u containerd"
done

step "a filesystem of $work_size for the work trees"
for tool in mkfs.ext4 systemd-escape; do command -v "$tool" >/dev/null || die "$tool is missing"; done
install -d -m 0700 "$data"
install -d -m 0755 "$data/alloc"
work_image=$(cat "$state/work-image" 2>/dev/null || echo "$work_image")
if [[ ! -f $work_image ]]; then
  [[ -z $(ls -A "$data/alloc") ]] || die "$data/alloc holds files; move them away first"
  # Made if it is not there, and otherwise left as it is.
  [[ -d $(dirname "$work_image") ]] || install -d -m 0700 "$(dirname "$work_image")"
  (($(numfmt --from=iec "$work_size") < $(df --output=avail -B1 "$(dirname "$work_image")" | tail -1))) ||
    die "not $work_size free for the work trees; set WANDA_WORK_SIZE or WANDA_WORK_DIR"
  truncate -s "$work_size" "$work_image.new"
  chmod 0600 "$work_image.new"
  mkfs.ext4 -q -F -m 0 "$work_image.new"
  mv "$work_image.new" "$work_image"
fi
echo "$work_image" >"$state/work-image"
printf '# Origin: wanda\n[Unit]\nDescription=Wanda guest work trees\nRequiresMountsFor=%s\n\n[Mount]\nWhat=%s\nWhere=%s\nType=ext4\nOptions=loop,nosuid,nodev\n\n[Install]\nWantedBy=multi-user.target\n' \
  "$(dirname "$work_image")" "$work_image" "$data/alloc" >"/etc/systemd/system/$work_unit"
systemctl daemon-reload
systemctl enable --quiet --now "$work_unit"

# Nomad's own authority and the two certificates it signs. They are made before Nomad starts, it
# answers nobody who shows none, and until the first token is taken only root can show one.
step "certificates: the client's key is the host account's to read, the others root's"
# `nomad tls` writes each key readable by root alone (0600) from the start.
command -v openssl >/dev/null || die "openssl is missing"
install -d -m 0755 "$tls"
if [[ ! -f $ca ]]; then
  (cd "$tls" && nomad tls ca create -days 3650)
fi
renew() { # renew NAME KIND: a certificate that is missing or ends within 90 days is made again
  if ! openssl x509 -noout -checkend $((90 * 86400)) -in "$tls/global-$1-nomad.pem" >/dev/null 2>&1; then
    rm -f "$tls/global-$1-nomad.pem" "$tls/global-$1-nomad-key.pem"
    (cd "$tls" && nomad tls cert create "$2" -days 825 -ca="$ca" -key="$tls/nomad-agent-ca-key.pem")
  fi
}
renew server -server
renew cli -cli
chmod 0600 "$tls/nomad-agent-ca-key.pem" "$tls/global-server-nomad-key.pem"
chmod 0644 "$ca" "$tls/global-server-nomad.pem" "$tls/global-cli-nomad.pem"
# An earlier run that stopped short may have left the client key open to the host's account.
if [[ ! -s $management ]]; then
  chown root:root "$tls/global-cli-nomad-key.pem"
  chmod 0600 "$tls/global-cli-nomad-key.pem"
fi

step "the Nomad service"
install -d -m 0755 /etc/nomad.d
install -m 0644 "$here/nomad.hcl" "$config"
install -m 0644 "$here/wanda-nomad.service" "$unit"
systemctl daemon-reload
systemctl enable --quiet wanda-nomad
systemctl restart wanda-nomad
export NOMAD_ADDR=https://127.0.0.1:4646 NOMAD_CACERT=$ca
export NOMAD_CLIENT_CERT=$tls/global-cli-nomad.pem NOMAD_CLIENT_KEY=$tls/global-cli-nomad-key.pem
api() { curl -fsS --cacert "$NOMAD_CACERT" --cert "$NOMAD_CLIENT_CERT" --key "$NOMAD_CLIENT_KEY" "$@"; }
led() { [[ $(api "$NOMAD_ADDR/v1/status/leader" 2>/dev/null || true) == *4647* ]]; } # its RPC port
for _ in $(seq 150); do
  ! led || break
  sleep 0.2
done
led || die "Nomad did not start: it has no leader. See journalctl -u wanda-nomad"

step "access"
if [[ ! -s $management ]]; then
  # Only a holder of the certificates can have asked before this. If one did, nothing here can be
  # trusted, and the script says so and stops.
  answer=$(nomad acl bootstrap -json) || die "Nomad's access control was already set up by something \
else: stop wanda-nomad, look for who did it, move $data away and run this again"
  (
    umask 077
    python3 -I -c 'import json,sys;print(json.load(sys.stdin)["SecretID"])' <<<"$answer" >"$management.new"
  )
  mv "$management.new" "$management"
  unset answer
fi
# The host shows the client certificate, so its account reads that key and no other. The account alone:
# a group of its may have other members.
chown "$owner" "$tls/global-cli-nomad-key.pem"
chmod 0400 "$tls/global-cli-nomad-key.pem"
NOMAD_TOKEN=$(cat "$management")
export NOMAD_TOKEN
nomad namespace apply -description "Wanda's guests" wanda
nomad acl policy apply -description "What Wanda's host can do" wanda-host "$here/host-policy.hcl"
for _ in $(seq 150); do
  [[ $(nomad node status -self -verbose 2>/dev/null || true) != *kata-linux* ]] || break
  sleep 0.2
done
nomad job run -detach -var "image=$image" "$here/wanda-guest.nomad.hcl"
token_file=$state/guests.env
token=
# Read, not sourced: the file is the host account's, and this runs as root.
[[ ! -s $token_file ]] || token=$(sed -n 's/^WANDA_NOMAD_TOKEN=//p' "$token_file")
# A token that Nomad no longer takes is replaced. It reaches curl through a pipe, not its arguments.
[[ -z $token ]] ||
  api -H @<(printf 'X-Nomad-Token: %s\n' "$token") "$NOMAD_ADDR/v1/acl/token/self" >/dev/null 2>&1 ||
  token=
[[ -n $token ]] || token=$(nomad acl token create -name=wanda-host -policy=wanda-host -json |
  python3 -I -c 'import json,sys;print(json.load(sys.stdin)["SecretID"])')
(
  umask 077
  printf 'WANDA_NOMAD_%s\n' "ADDR=$NOMAD_ADDR" "TOKEN=$token" "CACERT=$NOMAD_CACERT" \
    "CLIENT_CERT=$NOMAD_CLIENT_CERT" "CLIENT_KEY=$NOMAD_CLIENT_KEY" >"$token_file.new"
)
chown "$owner" "$token_file.new"
chmod 0400 "$token_file.new"
mv "$token_file.new" "$token_file"

step "a guest of each kernel, through Nomad"
NOMAD_TOKEN=$token # the host token, as the Wanda host will hold it
# The token reaches curl through a pipe: every account can read a process's arguments.
asked() { api -H @<(printf 'X-Nomad-Token: %s\n' "$NOMAD_TOKEN") "$@"; }
for kernel in "${kernels[@]}"; do # each kernel's guest must start, answer and end
  key=install-$kernel-$RANDOM$RANDOM
  job=$(asked -X POST \
    "$NOMAD_ADDR/v1/job/wanda-guest/dispatch?namespace=wanda" \
    -d "{\"Meta\":{\"session\":\"$key\",\"kernel\":\"$kernel\"},\"IdPrefixTemplate\":\"$key\"}" |
    python3 -I -c 'import json,sys;print(json.load(sys.stdin)["DispatchedJobID"])')
  allocation=
  for _ in $(seq 300); do
    allocation=$(asked \
      "$NOMAD_ADDR/v1/job/${job//\//%2F}/allocations?namespace=wanda" |
      python3 -I -c 'import json,sys;print(next((a["ID"] for a in json.load(sys.stdin) if a["ClientStatus"]=="running"),""))')
    [[ -z $allocation ]] || break
    sleep 0.2
  done
  [[ -n $allocation ]] || {
    nomad job status -namespace wanda "$job"
    die "no $kernel guest started"
  }
  inside() { timeout 60 nomad alloc exec -namespace wanda -i=false -t=false -task guest "$allocation" "$@"; }
  echo "$kernel: $(inside uname -srm)"
  # The network must be the loopback interface and nothing else.
  # Asked with ip: the Asterinas guest has no /proc/net to read.
  interfaces=$(inside sh -c '/sbin/ip -o link | cut -d: -f2 | tr -d " " | sort | tr "\n" " "')
  [[ $interfaces == "lo " ]] || die "the $kernel guest has these network interfaces: $interfaces"
  inside sh -c 'cd /alloc/data && echo ok >check && git init -q g && python3 -c "print(open(\"check\").read().strip())"'
  inside wanda-executor --sole --wipe --root /alloc/data
  # The guest goes and takes this command with it, so Nomad is asked whether it ended.
  inside wanda-executor --sole --end || true
  ended=
  for _ in $(seq 150); do
    ended=$(asked "$NOMAD_ADDR/v1/job/${job//\//%2F}/allocations?namespace=wanda" |
      python3 -I -c 'import json,sys;print(all(a["ClientStatus"] in ("complete","failed","lost") for a in json.load(sys.stdin)))')
    [[ $ended != True ]] || break
    sleep 0.2
  done
  [[ $ended == True ]] || die "the $kernel guest did not end"
done

echo
echo "Done. Wanda's host reads Nomad's address, its token and its certificate from $token_file."
