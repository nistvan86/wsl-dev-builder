#!/usr/bin/env bash
set -Eeuo pipefail

[[ -z "${1:-}" ]] || { printf '[openssh-server] Uses the Ubuntu package version\n' >&2; exit 1; }
module_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
systemctl disable --now ssh.service ssh.socket

install -o root -g root -m 0644 "$module_dir/sshd.conf" /etc/ssh/sshd_config.d/00-wsl-dev-builder.conf
install -o root -g root -m 0755 "$module_dir/enable-ssh.sh" /usr/local/lib/wsl-dev-builder/enable-ssh.sh
# ssh-keygen -A will create fresh host keys when an instance is opted in.
rm -f -- /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub
