#!/usr/bin/env bash
set -Eeuo pipefail

[[ -z "${1:-}" ]] || { printf '[preview] Uses the bundled wrapper\n' >&2; exit 1; }
[[ $EUID == 0 && $(id -u ubuntu) == 1000 ]] || {
  printf '[preview] Run as root with the ubuntu account at UID 1000\n' >&2
  exit 1
}
module_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$module_dir/service.sh"
exec 9>/run/wsl-dev-builder-preview.lock
flock 9

install -d -o root -g root -m 0755 "$install_dir" "$(dirname "$unit")" /usr/local/bin
if [[ -e "$unit" && ! -f "$install_dir/daemon.py" ]]; then
  printf '[preview] Existing unit at %s. Resolve this conflict before installing.\n' "$unit" >&2
  exit 1
fi

# Stage and validate all scripts before replacing a running installation.
stage=$(mktemp -d "$install_dir/.stage.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
install -m 0755 "$module_dir"/{daemon.py,preview.py,preview-setup.py,uninstall.sh} "$stage/"
install -m 0644 "$module_dir"/{service.sh,preview.service} "$stage/"
/usr/bin/python3 -m py_compile "$stage"/*.py
bash -n "$stage/uninstall.sh"
bash -n "$stage/service.sh"

changed=false
if ! cmp -s "$stage/daemon.py" "$install_dir/daemon.py" ||
   ! cmp -s "$stage/preview.service" "$unit"; then
  changed=true
fi
mv -fT "$stage/daemon.py" "$install_dir/daemon.py"
mv -fT "$stage/service.sh" "$install_dir/service.sh"
mv -fT "$stage/uninstall.sh" "$install_dir/uninstall.sh"
mv -fT "$stage/preview.service" "$unit"
mv -fT "$stage/preview.py" /usr/local/bin/preview
mv -fT "$stage/preview-setup.py" /usr/local/bin/preview-setup
as_ubuntu /usr/local/bin/preview --help >/dev/null
as_ubuntu /usr/local/bin/preview-setup --help >/dev/null

# Enable only for ubuntu, including during image builds without a user manager.
as_ubuntu mkdir -p "$wants"
if [[ $(as_ubuntu readlink "$wants/preview.service" || :) != "$unit" ]]; then
  as_ubuntu ln -s "$unit" "$wants/preview.service"
fi

if [[ ! -e "$linger" ]]; then
  printf '[preview] Enabling lingering for ubuntu to keep previews available after logout\n'
fi
if [[ ! -d /run/systemd/system ]]; then
  install -d -o root -g root -m 0755 /var/lib/systemd/linger
  touch "$linger"
  printf '[preview] Systemd is offline. preview.service will start with the ubuntu user manager.\n'
  exit 0
fi

trap 'printf "[preview] Check loginctl show-user ubuntu, systemctl status user@1000.service and journalctl --user -u preview.service as ubuntu.\n" >&2' ERR
loginctl enable-linger ubuntu
systemctl start user@1000.service
userctl daemon-reload
check_unit
userctl is-enabled preview.service
if [[ "$changed" == true ]] && userctl is-active --quiet preview.service; then
  printf '[preview] Restarting upgraded daemon. Running previews will stop.\n'
  userctl restart preview.service
else
  userctl start preview.service
fi
userctl is-active --quiet preview.service
