#!/usr/bin/env bash
# Run only inside a dedicated Incus guest with systemd, ubuntu (UID 1000)
# and the dependencies from packages/preview/system-packages.txt installed.
set -Eeuo pipefail

if [[ $# != 1 || ${1:-} != --disposable || $EUID != 0 ]] ||
   [[ $(systemd-detect-virt --container) != lxc || $(id -u ubuntu) != 1000 ]]; then
  printf 'Usage: run as root inside a disposable Incus guest with --disposable\n' >&2
  exit 1
fi

package=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../packages/preview" && pwd)
source "$package/service.sh"
cd /home/ubuntu
profile=(/home/ubuntu/.ssh/preview{.conf,-port,_ed25519,_ed25519.pub,_known_hosts})
dropin=/etc/systemd/user/preview.service.d
socket=/run/user/1000/preview/daemon.sock
for path in "$unit" "$install_dir" "$wants/preview.service" "$linger" "$dropin" "$socket" \
    /usr/local/bin/preview{,-setup} /home/ubuntu/.config/systemd/user/preview.service{,.d} \
    "${profile[@]}" \
    /etc/systemd/user/preview.service /usr/lib/systemd/user/preview.service; do
  if [[ -e "$path" || -L "$path" ]]; then
    printf 'Refusing to overwrite %s\n' "$path" >&2
    exit 1
  fi
done
if systemctl is-active --quiet user@1000.service; then
  printf 'Use a fresh guest without an existing ubuntu user manager\n' >&2
  exit 1
fi

work=$(mktemp -d)
chmod 0755 "$work"
cleanup() {
  if [[ -f "$install_dir/uninstall.sh" ]]; then
    bash "$install_dir/uninstall.sh" --disable-linger
  fi
  rm -f -- "$dropin/test.conf" /usr/local/bin/preview
  rmdir "$dropin"
  as_ubuntu rm -f -- "${profile[@]}"
  rm -rf -- "$work"
}
mkdir "$dropin"
trap cleanup EXIT
trap 'journalctl -b -u user@1000.service --no-pager -n 40 >&2' ERR

# The daemon must use its service PATH, even when the CLI has a different one.
cat > "$work/ssh" <<'SSH'
#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' '{"msg":"forwarding started","forwardingType":"TCP","addr":"127.0.0.1:25083"}'
exec cat
SSH
chmod 0755 "$work/ssh"
printf '[Service]\nEnvironment=PATH=%s:/usr/bin:/bin\n' "$work" > "$dropin/test.conf"
ssh-keygen -q -t ed25519 -N '' -f "$work/host"
setup() {
  runuser -u ubuntu -- env -i HOME=/home/ubuntu PATH=/usr/local/bin:/usr/bin:/bin \
    preview-setup 127.0.0.1 < "$work/host.pub"
}
daemon_pid() { userctl show -p MainPID --value preview.service; }

printf 'Testing fresh provisioning and repeat setup\n'
bash "$package/provision.sh"
setup > "$work/public"
pid=$(daemon_pid)
bash "$package/provision.sh"
setup | cmp "$work/public" -
[[ $(daemon_pid) == "$pid" ]]
[[ $(loginctl show-user ubuntu -p Linger --value) == yes ]]
sha256sum "${profile[@]}" > "$work/profile.sha256"

printf 'Testing automatic startup without an interactive login\n'
[[ -S "$socket" && -z $(loginctl show-user ubuntu -p Sessions --value) ]]
userctl is-enabled --quiet preview.service
userctl is-active --quiet preview.service
as_ubuntu env -u XDG_RUNTIME_DIR -u DBUS_SESSION_BUS_ADDRESS preview list --json | grep -Fxq '[]'

printf 'Testing upgrade from an existing wrapper and profile\n'
bash "$install_dir/uninstall.sh"
[[ -e "$linger" && ! -e "$socket" && ! -e "$wants/preview.service" ]]
printf '#!/bin/sh\nexit 1\n' > /usr/local/bin/preview
chmod 0755 /usr/local/bin/preview
bash "$package/provision.sh"
cmp "$package/preview.py" /usr/local/bin/preview
sha256sum -c "$work/profile.sha256"

printf 'Testing recovery after abrupt daemon death\n'
group=$(userctl show -p ControlGroup --value preview.service)
[[ "$group" == */preview.service ]]
manager=/sys/fs/cgroup$group/manager
[[ -f "$manager/cgroup.kill" ]]
port=$(/usr/bin/python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
child=/run/user/1000/preview-test-child
cat > "$work/app" <<'APP'
#!/usr/bin/env bash
setsid bash -c 'trap "" HUP TERM; echo $$ > "$1"; exec sleep 120' _ "$1" &
wait
APP
chmod 0755 "$work/app"
start_preview() {
  pid=$(daemon_pid)
  as_ubuntu preview -d "$port" -- "$work/app" "$child"
  read_preview
}
read_preview() {
  local process
  for _ in {1..100}; do
    [[ -s "$child" ]] && break
    sleep 0.1
  done
  descendant=$(cat "$child")
  rm -f -- "$child"
  read -r app tunnel < <(as_ubuntu preview status "$port" --json | /usr/bin/python3 -c '
import json, sys
info = json.load(sys.stdin)
assert info["state"] == "running"
print(info["app_pid"], info["tunnel_pid"])
')
  grep -q "/port-$port$" "/proc/$tunnel/cgroup"
  for process in "$app" "$descendant"; do
    grep -q "/port-$port/app$" "/proc/$process/cgroup"
  done
}

check_removed() {
  local process
  for process in "$pid" "$app" "$tunnel" "$descendant"; do
    [[ ! -e /proc/$process ]]
  done
}

start_preview
original_tunnel=$tunnel
for _ in 1 2; do
  old_app=$app
  old_descendant=$descendant
  as_ubuntu preview restart-app "$port"
  read_preview
  [[ $tunnel == "$original_tunnel" && $app != "$old_app" ]]
  [[ ! -e /proc/$old_app && ! -e /proc/$old_descendant ]]
done
printf '1\n' > "$manager/cgroup.kill"
for _ in {1..150}; do
  replacement=$(daemon_pid)
  if [[ "$replacement" != 0 && "$replacement" != "$pid" ]] &&
     userctl is-active --quiet preview.service; then
    break
  fi
  sleep 0.1
done
[[ "$replacement" != 0 && "$replacement" != "$pid" ]]
check_removed

printf 'Testing service stop with an active preview and setsid descendant\n'
start_preview
userctl stop preview.service
check_removed
[[ ! -e "$socket" ]]
userctl start preview.service

printf 'Testing uninstall and profile preservation\n'
bash "$install_dir/uninstall.sh" --disable-linger
for path in "$socket" "$unit" "$install_dir" "$linger" "$wants/preview.service" \
    /usr/local/bin/preview{,-setup}; do
  [[ ! -e "$path" && ! -L "$path" ]]
done
sha256sum -c "$work/profile.sha256"
printf 'Preview systemd integration checks passed\n'
