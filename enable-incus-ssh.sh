#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  printf 'Usage: %s [--project PROJECT] [--hostname HOST] [REMOTE:]INSTANCE PUBLIC_KEY_FILE\n' "${0##*/}"
}

project=default
hostname=
while (( $# )); do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --project|--hostname)
      if [[ -z "${2:-}" || "$2" == -* ]]; then usage >&2; exit 2; fi
      case "$1" in
        --project) project=$2 ;;
        --hostname) hostname=$2 ;;
      esac
      shift 2
      ;;
    --) shift; break ;;
    -*) usage >&2; exit 2 ;;
    *) break ;;
  esac
done
if (( $# != 2 )) || [[ "$1" == -* ]]; then usage >&2; exit 2; fi
instance=$1
public_key=$2
if [[ "$instance" != *:* ]]; then instance="local:$instance"; fi
alias_name=${instance#*:}
[[ "$alias_name" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || { printf 'Invalid instance name\n' >&2; exit 2; }
if [[ -z "$hostname" && "${instance%%:*}" == local ]]; then hostname="$alias_name.incus"; fi
if [[ -n "$hostname" && ! "$hostname" =~ ^[A-Za-z0-9:][A-Za-z0-9.:-]*$ ]]; then
  printf 'Invalid SSH hostname\n' >&2
  exit 2
fi
[[ -f "$public_key" && -r "$public_key" ]] || { printf 'Cannot read public-key file: %s\n' "$public_key" >&2; exit 1; }
mapfile -n 2 -t lines < "$public_key"
if (( ${#lines[@]} != 1 )); then
  printf 'Expected one OpenSSH public key\n' >&2
  exit 1
fi
key=${lines[0]%$'\r'}
# Only transmit public-key records. The guest verifies the key material.
if (( ${#key} > 8192 )) || [[ ! "$key" =~ ^(ssh-|ecdsa-|sk-)[A-Za-z0-9@._+-]+[[:blank:]]+[A-Za-z0-9+/=]+([[:blank:]].*)?$ ]]; then
  printf 'Expected an OpenSSH public-key file\n' >&2
  exit 1
fi
printf '%s\n' "$key" | incus --project="$project" exec "$instance" --mode=non-interactive -- \
  /usr/local/lib/wsl-dev-builder/enable-ssh.sh

if [[ -z "$hostname" ]]; then
  printf 'SSH is enabled. Pass --hostname for an SSH config entry for this remote.\n'
  exit 0
fi

printf -v entry 'Host %s\n    HostName %s\n    User ubuntu' "$alias_name" "$hostname"
identity=${public_key%.pub}
if [[ "$identity" != "$public_key" && -f "$identity" ]]; then
  if [[ "$identity" != /* ]]; then identity="$PWD/$identity"; fi
  # Skip paths with characters that would affect OpenSSH expansion or quoting.
  if [[ ! "$identity" =~ [[:cntrl:]] && "$identity" != *['%"$\']* ]]; then
    printf -v entry '%s\n    IdentityFile "%s"\n    IdentitiesOnly yes' "$entry" "$identity"
  fi
fi
printf '\n%s\n' "$entry"

config="$HOME/.ssh/config"
has_alias() {
  [[ -f "$config" ]] || return 1
  awk -v alias_name="$alias_name" '
    { sub(/#.*/, ""); gsub(/=/, " "); gsub(/"/, "") }
    tolower($1) == "host" {
      for (i = 2; i <= NF; i++) {
        if (tolower($i) == tolower(alias_name)) found = 1
      }
    }
    END { exit !found }
  ' "$config"
}
if has_alias; then
  printf '\nHost %s already exists in %s.\n' "$alias_name" "$config"
  exit 0
fi
if [[ ! -t 0 || ! -t 1 ]]; then exit 0; fi
if ! read -r -p "Append this entry to $config? [y/N] " answer; then exit 0; fi
case "$answer" in
  y|Y|yes|YES|Yes)
    umask 077
    mkdir -p -- "$HOME/.ssh"
    if ! has_alias; then
      printf '\n%s\n' "$entry" >> "$config"
      printf 'Added %s to %s\n' "$alias_name" "$config"
    fi
    ;;
esac
