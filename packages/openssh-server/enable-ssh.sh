#!/usr/bin/env bash
set -Eeuo pipefail

die() { printf '[enable-ssh] ERROR: %s\n' "$*" >&2; exit 1; }
[[ "$(id -u)" == 0 ]] || die 'run this command as root'
key_dir=/etc/ssh/wsl-dev-builder-authorized-keys
[[ -f /etc/ssh/sshd_config.d/00-wsl-dev-builder.conf ]] || die 'the openssh-server module is required'

umask 077
install -d -o root -g root -m 0755 "$key_dir"
key_file=$(mktemp "$key_dir/.key.XXXXXXXX")
trap 'rm -f -- "$key_file"' EXIT

# Handle a single OpenSSH public key, including a Windows-style CRLF.
# Reject options, private keys, and multiline input before changing SSH access.
head -c 8193 > "$key_file"
(( $(wc -c < "$key_file") <= 8192 )) || die 'public-key file is too large'
mapfile -t lines < "$key_file"
(( ${#lines[@]} == 1 )) || die 'expected one OpenSSH public key'
public_key=${lines[0]%$'\r'}
[[ "$public_key" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)[[:blank:]]+[A-Za-z0-9+/=]+([[:blank:]].*)?$ ]] \
  || die 'expected an OpenSSH public key without authorized_keys options'
printf '%s\n' "$public_key" > "$key_file"
ssh-keygen -l -f "$key_file" >/dev/null || die 'invalid OpenSSH public key'

ssh-keygen -A
install -d -o root -g root -m 0755 /run/sshd
/usr/sbin/sshd -t
# sshd checks this file as ubuntu, so it must be readable by ubuntu.
chmod 0644 "$key_file"
mv -fT -- "$key_file" "$key_dir/ubuntu"
systemctl unmask ssh.service
systemctl enable --now ssh.service
printf '[enable-ssh] SSH is enabled for ubuntu\n'
