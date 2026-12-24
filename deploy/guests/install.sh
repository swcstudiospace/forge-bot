#!/usr/bin/env bash
# Origin: forge
# Sets this machine up to run Forge's guests: Kata (Asterinas and Linux guest kernels) as two Docker
# runtimes, and a single-node Nomad that listens on this machine only (docs/GUESTS.md).
#
#   sudo deploy/guests/install.sh              install, or bring an earlier install up to date
#   sudo deploy/guests/install.sh --uninstall  take it out again; guest work trees are kept
#
# It does not restart Docker (it reloads it), so running containers keep running. It refuses a
# machine where Nomad or Kata were set up by something else.
set -euo pipefail

nomad_version=2.1.1
nomad_sha256=073084f7690fdaea756ff1eff8b669b25c3a6c17778f19ae0c47606973ed3f39
kata_release=3.28.0-20261222-asterinas
kata_tarball=kata-static-3.28.0-asterinas-amd64.tar.zst
kata_sha256=80fe1712b4dfe5cc7505c683ee299925c28ef4e606d30e5f9a0ff1ddc5058a13

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)
cache=/var/cache/forge-guests
state=/etc/forge
marker=$state/guests.installed
data=/var/lib/forge-nomad
config=/etc/nomad.d/forge.hcl
unit=/etc/systemd/system/forge-nomad.service
daemon=/etc/docker/daemon.json
log=/var/log/forge-guests-install.log
kernels=(asterinas linux)

die() { echo "install: $*" >&2; exit 1; }
step() { echo "== $*"; }

[[ $EUID -eq 0 ]] || die "run it with sudo"
owner=${SUDO_USER:-}
[[ -n $owner && $owner != root ]] || die "run it with sudo from the account that runs Forge's host"
group=$(id -gn "$owner")

install -m 0644 /dev/null "$log"
exec > >(tee -a "$log") 2>&1

# The two runtimes, added to or taken out of Docker's configuration, which is checked before it is
# used.
docker_runtimes() { # docker_runtimes add|remove
  local next
  next=$(mktemp)
  python3 -I - "$1" "$daemon" "$next" <<'PY'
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
    elif runtimes.get(name) == wanted:
        del runtimes[name]
if runtimes:
    config["runtimes"] = runtimes
else:
    config.pop("runtimes", None)
with open(out, "w") as file:
    json.dump(config, file, indent=2)
    file.write("\n")
PY
  dockerd --validate --config-file="$next" >/dev/null || die "Docker would refuse the new $daemon; nothing changed"
  if [[ -f $daemon && ! -f $daemon.before-forge ]]; then cp -p "$daemon" "$daemon.before-forge"; fi
  install -m 0644 "$next" "$daemon"
  rm -f "$next"
  systemctl reload docker
}

uninstall() {
  [[ -f $marker ]] || die "there is no install of this script to take out"
  step "stopping Nomad and its guests"
  systemctl disable --now forge-nomad 2>/dev/null || true
  for id in $(docker ps -aq --filter name=guest-); do
    case $(docker inspect -f '{{.HostConfig.Runtime}}' "$id") in kata-*) docker rm -f "$id" >/dev/null ;; esac
  done
  step "removing the runtimes, Nomad and Kata"
  docker_runtimes remove
  rm -f "$unit" "$config" /usr/local/bin/nomad
  for kernel in "${kernels[@]}"; do
    rm -f "/usr/local/bin/containerd-shim-kata-$kernel-v2" "/etc/kata-containers/forge-$kernel.toml"
  done
  systemctl daemon-reload
  rm -rf /opt/kata
  rm -rf "$state"
  echo "Taken out. Guest work trees and Nomad's state are still in $data; remove them when you like."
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
if [[ ! -f $marker ]]; then
  [[ ! -e /opt/kata ]] || die "/opt/kata exists and this script did not put it there"
  ! command -v nomad >/dev/null || die "a Nomad is already installed at $(command -v nomad)"
  [[ ! -e /etc/nomad.d ]] || die "/etc/nomad.d exists"
  [[ -z $(systemctl list-unit-files --no-legend 'nomad*') ]] || die "a Nomad service exists"
  [[ -z $(ss -Hltn 'sport >= :4646 and sport <= :4648') ]] || die "something listens on ports 4646 to 4648"
  [[ ! -e $data ]] || echo "keeping what is already in $data"
fi
install -d -m 0755 "$cache" "$state"
: >"$marker"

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

step "Kata $kata_release"
if [[ $(cat /opt/kata/.forge-release 2>/dev/null || true) != "$kata_release" ]]; then
  fetch "$kata_tarball" "$kata_sha256" \
    "https://github.com/asterinas/kata-containers/releases/download/$kata_release/$kata_tarball"
  rm -rf /opt/kata
  tar --zstd --no-same-owner -xf "$cache/$kata_tarball" -C / ./opt/kata
  echo "$kata_release" >/opt/kata/.forge-release
fi
install -d -m 0755 /etc/kata-containers
for kernel in "${kernels[@]}"; do
  source=$kernel
  [[ $kernel != linux ]] || source=qemu
  # The release names the host's virtiofsd; use the one it ships. The machine is sized once, when it
  # starts, since adding memory to a running one is not something both kernels can be counted on for.
  sed -e 's#^virtio_fs_daemon = .*#virtio_fs_daemon = "/opt/kata/libexec/virtiofsd"#' \
    -e 's#^valid_virtio_fs_daemon_paths = .*#valid_virtio_fs_daemon_paths = ["/opt/kata/libexec/virtiofsd"]#' \
    -e 's#^static_sandbox_resource_mgmt = .*#static_sandbox_resource_mgmt = true#' \
    -e 's#^default_memory = .*#default_memory = 512#' \
    "/opt/kata/share/defaults/kata-containers/configuration-$source.toml" >"/etc/kata-containers/forge-$kernel.toml"
  printf '#!/bin/sh\n# Origin: forge\nKATA_CONF_FILE=/etc/kata-containers/forge-%s.toml exec /opt/kata/bin/containerd-shim-kata-v2 "$@"\n' \
    "$kernel" >"/usr/local/bin/containerd-shim-kata-$kernel-v2"
  chmod 0755 "/usr/local/bin/containerd-shim-kata-$kernel-v2"
done

step "Docker runtimes"
running=$(docker ps -q | wc -l)
docker_runtimes add
for _ in $(seq 50); do
  [[ $(docker info --format '{{range $name, $_ := .Runtimes}}{{$name}} {{end}}') != *kata-linux* ]] || break
  sleep 0.2
done
[[ $(docker ps -q | wc -l) -ge $running ]] || die "a running container stopped; look before going on"

step "the guest image"
docker build -q -f "$here/Dockerfile" -t forge-guest:1 "$repo"
for kernel in "${kernels[@]}"; do
  timeout 180 docker run --rm --network none --runtime "kata-$kernel" forge-guest:1 uname -srm ||
    die "Docker cannot start a $kernel guest; see journalctl -u containerd"
done

step "the Nomad service"
install -d -m 0755 /etc/nomad.d
install -d -m 0700 "$data"
install -m 0644 "$here/nomad.hcl" "$config"
install -m 0644 "$here/forge-nomad.service" "$unit"
systemctl daemon-reload
systemctl enable --quiet forge-nomad
systemctl restart forge-nomad
export NOMAD_ADDR=http://127.0.0.1:4646
for _ in $(seq 150); do
  [[ $(curl -fsS "$NOMAD_ADDR/v1/status/leader" 2>/dev/null || true) != *4647* ]] || break
  sleep 0.2
done

step "access"
management=$state/nomad-management.token
if [[ ! -s $management ]]; then
  (umask 077; nomad acl bootstrap -json | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["SecretID"])' >"$management")
fi
NOMAD_TOKEN=$(cat "$management")
export NOMAD_TOKEN
nomad namespace apply -description "Forge's guests" forge
nomad acl policy apply -description "What Forge's host can do" forge-host "$here/host-policy.hcl"
for _ in $(seq 150); do
  [[ $(nomad node status -self -verbose 2>/dev/null || true) != *kata-linux* ]] || break
  sleep 0.2
done
nomad job run -detach "$here/forge-guest.nomad.hcl"
token_file=$state/guests.env
if [[ ! -s $token_file ]]; then
  token=$(nomad acl token create -name=forge-host -policy=forge-host -json |
    python3 -I -c 'import json,sys;print(json.load(sys.stdin)["SecretID"])')
  (umask 027; printf 'FORGE_NOMAD_ADDR=%s\nFORGE_NOMAD_TOKEN=%s\n' "$NOMAD_ADDR" "$token" >"$token_file")
  chgrp "$group" "$token_file"
fi

step "a guest of each kernel, through Nomad"
# shellcheck disable=SC1090
NOMAD_TOKEN=$(. "$token_file" && echo "$FORGE_NOMAD_TOKEN")
for kernel in "${kernels[@]}"; do
  key=install-$kernel-$RANDOM$RANDOM
  job=$(curl -fsS -X POST -H "X-Nomad-Token: $NOMAD_TOKEN" \
    "$NOMAD_ADDR/v1/job/forge-guest/dispatch?namespace=forge" \
    -d "{\"Meta\":{\"session\":\"$key\",\"kernel\":\"$kernel\"},\"IdPrefixTemplate\":\"$key\"}" |
    python3 -I -c 'import json,sys;print(json.load(sys.stdin)["DispatchedJobID"])')
  allocation=
  for _ in $(seq 300); do
    allocation=$(curl -fsS -H "X-Nomad-Token: $NOMAD_TOKEN" \
      "$NOMAD_ADDR/v1/job/${job//\//%2F}/allocations?namespace=forge" |
      python3 -I -c 'import json,sys;print(next((a["ID"] for a in json.load(sys.stdin) if a["ClientStatus"]=="running"),""))')
    [[ -z $allocation ]] || break
    sleep 0.2
  done
  [[ -n $allocation ]] || { nomad job status -namespace forge "$job"; die "no $kernel guest started"; }
  inside() { timeout 60 nomad alloc exec -namespace forge -i=false -t=false -task guest "$allocation" "$@"; }
  echo "$kernel: $(inside uname -srm)"
  # The network must be the loopback interface and nothing else.
  interfaces=$(inside sh -c 'tail -n +3 /proc/net/dev | cut -d: -f1 | tr -d " " | sort | tr "\n" " "')
  [[ $interfaces == "lo " ]] || die "the $kernel guest has these network interfaces: $interfaces"
  inside sh -c 'cd /alloc/data && echo ok >check && git init -q g && python3 -c "print(open(\"check\").read().strip())"'
  inside forge-executor --sole --wipe --root /alloc/data
  inside forge-executor --sole --end || true
done

echo
echo "Done. Forge's host reads Nomad's address and its token from $token_file."
