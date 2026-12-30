#!/usr/bin/env bash
set -Eeuo pipefail

if (( $# > 1 )) || [[ -n "${1:-}" && "$1" != --disable-linger ]]; then
  printf 'Usage: %s [--disable-linger]\n' "$0" >&2
  exit 1
fi
[[ $EUID == 0 && $(id -u ubuntu) == 1000 ]] || {
  printf '[preview] Run as root with the ubuntu account at UID 1000\n' >&2
  exit 1
}
source /usr/local/lib/wsl-dev-builder/preview/service.sh
exec 9>/run/wsl-dev-builder-preview.lock
flock 9

running=false
if [[ -d /run/systemd/system ]] && systemctl is-active --quiet user@1000.service; then
  running=true
  check_unit
  userctl stop preview.service
fi
# Only remove the link this package installed. Never follow home-directory
# symlinks with root privileges.
if as_ubuntu test -L "$wants/preview.service" &&
   [[ $(as_ubuntu readlink "$wants/preview.service") == "$unit" ]]; then
  as_ubuntu rm "$wants/preview.service"
fi
rm -f -- "$unit" /usr/local/bin/preview /usr/local/bin/preview-setup "$install_dir/daemon.py"
if [[ "$running" == true ]]; then
  userctl daemon-reload
fi
if [[ "${1:-}" == --disable-linger ]]; then
  if [[ -d /run/systemd/system ]]; then
    loginctl disable-linger ubuntu
  else
    rm -f -- "$linger"
  fi
fi
rm -f -- "$install_dir/service.sh" "$install_dir/uninstall.sh"
rmdir --ignore-fail-on-non-empty "$install_dir"
