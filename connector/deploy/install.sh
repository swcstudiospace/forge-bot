#!/usr/bin/env bash
# Origin: wanda
# Installs or removes the Wanda connector from what deploy/build.sh built. Run with sudo.
set -euo pipefail

usage() {
  cat <<'HELP'
Usage:
  sudo DIST/deploy/install.sh --domain NAME --tree DIR --access read|edit|work \
       --allow-from NGINX_SITE [--user NAME] [--kernel linux|asterinas] \
       [--agree-tos --email ADDRESS]
  sudo DIST/deploy/install.sh --uninstall [--purge]

  --domain      the public name of the connector; its DNS must point here first
  --tree        the one directory that the tools work in. Only with --access read may it
                overlap the checkout that the connector was built from
  --access      read: read and search. edit: also change files.
                work: also run commands, without Wanda asking first; every tool then
                runs in a guest without a network (deploy/guests/install.sh comes first)
  --allow-from  an nginx site of yours whose allow lines admit Claude's servers only
  --user        whose files the tools work on (default: the owner of --tree)
  --kernel      with --access work, the guest's kernel (default: linux)
  --agree-tos   with --email, only where certbot has no account yet: you accept
                the terms of Let's Encrypt, and it may write to ADDRESS
  --purge       with --uninstall, also delete the sign-in secrets and the sessions
HELP
}

die() {
  echo "install.sh: $*" >&2
  exit 1
}

# A site that nginx refuses is taken out again: left in, it would stop nginx at its next start.
check_nginx() {
  if ! nginx -t; then
    rm -f -- /etc/nginx/sites-enabled/wanda-connector
    die "nginx refuses the site, so it is not enabled"
  fi
  systemctl reload nginx
}

domain="" tree="" access="" allow_from="" user="" kernel="linux" uninstall="no" purge="no"
account=()
while (($#)); do
  case "$1" in
  --domain) domain="${2:?}" && shift 2 ;;
  --tree) tree="${2:?}" && shift 2 ;;
  --access) access="${2:?}" && shift 2 ;;
  --allow-from) allow_from="${2:?}" && shift 2 ;;
  --user) user="${2:?}" && shift 2 ;;
  --kernel) kernel="${2:?}" && shift 2 ;;
  --agree-tos) account+=(--agree-tos) && shift ;;
  --email) account+=(--email "${2:?}") && shift 2 ;;
  --uninstall) uninstall="yes" && shift ;;
  --purge) purge="yes" && shift ;;
  -h | --help) usage && exit 0 ;;
  *) die "unknown option $1 (see --help)" ;;
  esac
done

[[ $(id -u) -eq 0 ]] || die "run it with sudo"
home=/opt/wanda-connector
etc=/etc/wanda-connector
units=/etc/systemd/system
site=/etc/nginx/sites-available/wanda-connector
guest="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/guest.sh"

# Takes the connector's guest out, where an earlier install with --access work set one up.
remove_guest() {
  [[ ! -e /etc/nomad.d/wanda-connector.hcl && ! -e /etc/wanda-bridge/guests.env && ! -e /etc/wanda-bridge/tls ]] ||
    "$guest" --remove
}

if [[ $uninstall == yes ]]; then
  systemctl disable --now wanda-connector.service wanda-bridge.socket wanda-bridge.service 2>/dev/null || true
  rm -f -- "$units/wanda-connector.service" "$units/wanda-bridge.service" "$units/wanda-bridge.socket" \
    /etc/nginx/sites-enabled/wanda-connector "$site"
  remove_guest
  rm -rf -- "$home" /run/wanda-bridge
  systemctl daemon-reload
  nginx -t && systemctl reload nginx || echo "nginx was not reloaded: check it with nginx -t" >&2
  if [[ $purge == yes ]]; then
    rm -rf -- "$etc" /etc/wanda-bridge /var/lib/wanda-connector /var/lib/wanda-bridge
    userdel wanda-front 2>/dev/null || true
    groupdel wanda-bridge 2>/dev/null || true
    echo "Removed, with its secrets and sessions."
  else
    echo "Removed. Its secrets ($etc) and sessions are kept; add --purge to delete them."
  fi
  exit 0
fi

dist="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
[[ -f $dist/wanda-bridge.tar.gz && -d $dist/app/node_modules ]] || die "run it from a folder that deploy/build.sh made"
[[ $domain =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+([a-z]{2,}|xn--[a-z0-9-]*[a-z0-9])$ ]] || die "--domain is not a host name"
[[ $access == read || $access == edit || $access == work ]] || die "--access must be read, edit or work"
[[ $kernel == linux || $kernel == asterinas ]] || die "--kernel must be linux or asterinas"
[[ $tree == /* && -d $tree ]] || die "--tree must be a directory, given from /"
tree="$(readlink -f "$tree")"
[[ $tree =~ ^/[A-Za-z0-9_./-]+$ ]] || die "--tree may hold only letters, digits, _ . - and /"
case "$tree/" in
// | /home/ | /data/ | /boot/* | /dev/* | /etc/* | /opt/* | /proc/* | /run/* | /sys/* | /tmp/* | /usr/* | /var/*)
  die "--tree is too wide, or part of the system"
  ;;
esac
user="${user:-$(stat -c %U "$tree")}"
[[ $user != root ]] || die "the tools may not run as root"
# `|| true`: with no such user, the check below says so instead of the script just ending.
user_home="$(getent passwd "$user" | cut -d: -f6 || true)"
[[ -n $user_home ]] || die "there is no user $user"
user_home="$(readlink -f "$user_home")"

# Every path that leads to the same file or folder: a bind mount gives it a second one.
aliases() {
  local path="$1" device fsroot target inside other_device other_root other_target other
  printf '%s\n' "$path"
  read -r device fsroot target < <(findmnt -rno MAJ:MIN,FSROOT,TARGET -T "$path")
  inside="${fsroot%/}${path#"${target%/}"}"
  while read -r other_device other_root other_target; do
    [[ $other_device == "$device" ]] || continue
    [[ $inside == "${other_root%/}" || $inside == "${other_root%/}"/* ]] || continue
    other="${other_target%/}${inside#"${other_root%/}"}"
    if [[ $other != "$path" && $other -ef $path ]]; then
      printf '%s\n' "$other"
    fi
  done < <(findmnt -rno MAJ:MIN,FSROOT,TARGET)
}
# All paths of the home folder are hidden, and the tree may be none of them nor hold one.
mapfile -t homes < <(aliases "$user_home")
# Whether the second path is the first or lies in it, by any name of either.
holds() {
  local above="$2"
  while :; do
    [[ ! $above -ef $1 ]] || return 0
    [[ $above != / ]] || return 1
    above="$(dirname "$above")"
  done
}
for home_path in "${homes[@]}"; do
  ! holds "$tree" "$home_path" || die "--tree may not be a home folder or hold one"
  # A home outside /home and /root is named in the unit file, which a space would break.
  [[ $home_path == /home/* || $home_path == /root || $home_path == /root/* || $home_path =~ ^/[A-Za-z0-9_./-]+$ ]] ||
    die "the home folder $home_path cannot be named in a unit file"
done
# What is built is installed as root, so no tool may be able to change it or what it is built
# from: neither may lie in the tree, and the tree may not lie in them. With --access read no tool
# writes and the tree is mounted read-only, so there the checkout, though never the built folder,
# may overlap the tree.
[[ -f $dist/source ]] || die "$dist/source is missing: build again with deploy/build.sh"
# For read access the checkout is left out here: deploy/read-only.awk then checks the mounts.
guarded="$dist"
[[ $access == read ]] || guarded+=$'\n'"$(cat "$dist/source")"
while IFS= read -r built; do
  built="$(readlink -f "$built")"
  while IFS= read -r way; do
    if holds "$tree" "$way" || holds "$way" "$tree"; then
      die "--tree overlaps $built, which the next install runs as root: keep the built folder apart from the tree, and the clone too unless --access is read"
    fi
  done < <(aliases "$built")
done <<<"$guarded"
[[ $access != work || -f /etc/wanda/guest-image ]] ||
  die "install Wanda's guests first: sudo deploy/guests/install.sh"
[[ $tree != *"/."* ]] || die "--tree may not be a hidden folder or lie in one"
[[ -r $allow_from ]] || die "--allow-from must be an nginx site with allow lines"
! holds "$tree" "$(readlink -f "$allow_from")" || die "--allow-from may not be a file that a tool can change"
# Only the address is taken from a line, so nothing else of that file gets into the new site.
allow="$(sed -nE 's/^[[:space:]]*allow[[:space:]]+([0-9a-fA-F:./]+)[[:space:]]*;.*/        allow \1;/p' "$allow_from" | sort -u)"
[[ -n $allow ]] || die "$allow_from has no allow lines"
for tool in node nginx certbot curl systemctl findmnt; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
# PrivatePIDs, which keeps a command from seeing other processes, is silently ignored before 257.
version="$(systemctl --version | awk 'NR == 1 { print $2 }')"
((version >= 257)) || die "systemd $version is too old: 257 or later is needed"
grep -qw avx2 /proc/cpuinfo || command -v qemu-x86_64 >/dev/null || die "qemu-x86_64 is needed on this processor"
node="$(command -v node)"
[[ ! -f $etc/front.env ]] || grep -qx "PUBLIC_URL=https://$domain" "$etc/front.env" ||
  die "$etc/front.env is for another name; move it away first"

getent group wanda-bridge >/dev/null || groupadd --system wanda-bridge
id wanda-front >/dev/null 2>&1 ||
  useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin wanda-front

systemctl stop wanda-connector.service wanda-bridge.socket wanda-bridge.service 2>/dev/null || true

# The new files are made beside the old ones and then swapped in.
new="$home.new"
rm -rf -- "$new"
mkdir -p "$new/bridge"
tar -xzf "$dist/wanda-bridge.tar.gz" -C "$new/bridge" --no-same-owner
cp -R "$dist/app" "$new/app"
[[ -f $dist/commit ]] && cp "$dist/commit" "$new/commit"
chown -R root:root "$new"
chmod -R u=rwX,go=rX "$new"
rm -rf -- "$home"
mv "$new" "$home"
"$home/bridge/otp/Install" -minimal "$home/bridge/otp" >/dev/null

install -d -m 0755 "$etc"
printf '%s\n' \
  "WANDA_BRIDGE_TREE=$tree" \
  "WANDA_BRIDGE_STATE=/var/lib/wanda-bridge/sessions" \
  "WANDA_BRIDGE_ACCESS=$access" >"$etc/bridge.env"
[[ $access != work ]] || echo "WANDA_BRIDGE_KERNEL=$kernel" >>"$etc/bridge.env"
# The owner's own rules for single tools, if there are any (connector/README.md). They are root's,
# so that no tool can change what limits it.
rules=/etc/wanda-bridge/policy.json
if [[ -f $rules ]]; then
  chown root:root "$rules"
  chmod 0644 "$rules"
  echo "WANDA_BRIDGE_POLICY=$rules" >>"$etc/bridge.env"
fi

fresh="no"
if [[ ! -f $etc/front.env ]]; then
  fresh="yes"
  (umask 077 && "$node" "$home/app/bin/setup.mjs" "https://$domain" "$etc/front.env")
elif ! grep -q '^TASK_TOKEN=.' "$etc/front.env"; then
  # An install from before the task inbox gains its token. printf is the shell's own, so the token
  # is on no command line.
  token="$(head -c 32 /dev/urandom | base64 | tr -d '=\n' | tr '+/' '-_')"
  [[ -z $(tail -c 1 "$etc/front.env") ]] || echo >>"$etc/front.env"
  printf 'TASK_TOKEN=%s\n' "$token" >>"$etc/front.env"
  printf '\nSave this now. It is not shown again.\n\n  Task token:            %s\n\n' "$token"
fi

# In work access the guest writes the tree, not the bridge, which only has to reach Nomad.
guests_line=""
network_lines="PrivateNetwork=true"
if [[ $access == edit ]]; then
  tree_access="BindPaths=$tree"
else
  tree_access="BindReadOnlyPaths=$tree"
fi
if [[ $access == work ]]; then
  "$guest" --tree "$tree" --user "$user" --kernel "$kernel"
  guests_line="EnvironmentFile=/etc/wanda-bridge/guests.env"
  network_lines=$'IPAddressDeny=any\nIPAddressAllow=localhost'
else
  remove_guest
fi
# The unit covers /home and /root itself; a home elsewhere is named.
hidden=""
for home_path in "${homes[@]}"; do
  [[ $home_path == /home/* || $home_path == /root || $home_path == /root/* ]] || hidden+="$home_path:ro "
done

unit="$(<"$dist/deploy/wanda-bridge.service")"
unit="${unit//@USER@/$user}"
unit="${unit//@TREE_ACCESS@/$tree_access}"
unit="${unit//@GUESTS@/$guests_line}"
unit="${unit//@NETWORK@/$network_lines}"
unit="${unit//@HOMES@/$hidden}"
printf '%s\n' "$unit" >"$units/wanda-bridge.service"
install -m 0644 "$dist/deploy/wanda-bridge.socket" "$units/wanda-bridge.socket"
unit="$(<"$dist/deploy/wanda-connector.service")"
printf '%s\n' "${unit//@NODE@/$node}" >"$units/wanda-connector.service"
systemctl daemon-reload
systemctl start wanda-bridge.socket wanda-bridge.service
# --access read is all that lets the tree overlap the checkout, so before the connector is enabled
# the bridge's own list of mounts must show the tree as read-only.
if [[ $access == read ]]; then
  # With no process, MainPID is 0 and there is no /proc/0/mountinfo, so this fails then too.
  bridge_pid="$(systemctl show -P MainPID wanda-bridge.service)"
  # The folders that the unit lays an empty file system over (TemporaryFileSystem=).
  covered="/home /root /run ${homes[*]}"
  if ! awk -v tree="$tree" -v covered="$covered" -f "$dist/deploy/read-only.awk" "/proc/$bridge_pid/mountinfo"; then
    systemctl disable --now wanda-connector.service wanda-bridge.socket wanda-bridge.service
    die "the bridge does not see $tree as read-only, so the connector is off: journalctl -u wanda-bridge"
  fi
fi
systemctl enable wanda-bridge.socket wanda-bridge.service wanda-connector.service
systemctl start wanda-connector.service

template="$(<"$dist/deploy/nginx.conf")"
full="${template//@DOMAIN@/$domain}"
full="${full//@ALLOW@/$allow}"
if [[ ! -f /etc/letsencrypt/live/$domain/fullchain.pem ]]; then
  printf 'server {\n    listen 80;\n    server_name %s;\n}\n' "$domain" >"$site"
  ln -sfn "$site" /etc/nginx/sites-enabled/wanda-connector
  check_nginx
  if ! certbot certonly --nginx --non-interactive "${account[@]}" -d "$domain"; then
    rm -f -- /etc/nginx/sites-enabled/wanda-connector
    systemctl reload nginx
    die "certbot got no certificate (with no account yet, add --agree-tos --email ADDRESS)"
  fi
fi
printf '%s\n' "$full" >"$site"
ln -sfn "$site" /etc/nginx/sites-enabled/wanda-connector
check_nginx

# Both start in their own time, and the front finds the bridge when it listens.
health=""
for ((second = 0; second < 90; second++)); do
  health="$(curl -fsS -m 5 -H "Host: $domain" http://127.0.0.1:8790/health 2>/dev/null || true)"
  [[ $health != *'"bridge":true'* ]] || break
  sleep 1
done
systemctl is-active --quiet wanda-bridge.service || die "the bridge did not start: journalctl -u wanda-bridge"
systemctl is-active --quiet wanda-connector.service || die "the front did not start: journalctl -u wanda-connector"
[[ -n $health ]] || die "the front does not answer: journalctl -u wanda-connector"
[[ $health == *'"bridge":true'* ]] || die "the front cannot reach the bridge: $health"

echo
echo "Wanda's connector is running at https://$domain/mcp (access: $access)."
if [[ $fresh == no ]]; then
  echo "The sign-in secrets made earlier are unchanged."
fi
echo "Add it in Claude: Settings > Connectors > Add custom connector, with the URL and, under"
echo "advanced settings, the OAuth client ID and secret."
echo "Calls that your policy marks ask wait for you at https://$domain/approvals."
