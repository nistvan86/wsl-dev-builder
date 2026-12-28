#!/usr/bin/env bash
set -Eeuo pipefail

[[ -z "${1:-}" ]] || { printf '[codex-remote] Uses the installed Codex version\n' >&2; exit 1; }
module_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

remote_help=$(runuser -u ubuntu -- /home/ubuntu/.local/bin/codex remote-control --help)
[[ "$remote_help" == *--no-daemon* ]] || { printf '[codex-remote] Installed Codex does not support foreground Remote Control\n' >&2; exit 1; }

unit_dir=/etc/systemd/system
install -o root -g root -m 0644 "$module_dir"/codex-remote-control.{path,service} "$unit_dir/"
systemd-analyze verify "$unit_dir"/codex-remote-control.{path,service}
systemctl --root=/ enable codex-remote-control.path
