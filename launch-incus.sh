#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  printf 'Usage: %s [--project PROJECT] [--no-stacked-peer-signals] [REMOTE:]IMAGE [REMOTE:]INSTANCE\n' "${0##*/}"
}

project=default
stacked_peer_signals=true
while (( $# )); do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --project)
      if [[ -z "${2:-}" || "$2" == -* ]]; then usage >&2; exit 2; fi
      project=$2
      shift 2
      ;;
    --no-stacked-peer-signals)
      stacked_peer_signals=false
      shift
      ;;
    --) shift; break ;;
    -*) usage >&2; exit 2 ;;
    *) break ;;
  esac
done

if (( $# != 2 )) || [[ -z "$1" || -z "$2" || "$1" == -* || "$2" == -* ]]; then
  usage >&2
  exit 2
fi

image=$1
instance=$2
if [[ "$instance" != *:* ]]; then instance="local:$instance"; fi
if [[ "$image" != *:* ]]; then image="${instance%%:*}:$image"; fi

config=(--config security.privileged=false --config security.guestapi=false)
if [[ "$stacked_peer_signals" == true ]]; then
  config+=(--config 'raw.apparmor=signal peer=@{profile_name}//&unconfined,')
fi

incus --project="$project" launch "$image" "$instance" "${config[@]}"
printf 'Open an Ubuntu shell to start onboarding:\n'
printf '  incus %q exec %q -- su -l ubuntu\n' "--project=$project" "$instance"

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ssh_options=(--project "$project")
printf '\nOptional SSH setup for images built with openssh-server (use your public key):\n'
if [[ "${instance%%:*}" != local ]]; then
  printf 'Replace REACHABLE_HOST with the instance hostname or IP address.\n'
  ssh_options+=(--hostname REACHABLE_HOST)
fi
printf '  %q' "$script_dir/enable-incus-ssh.sh"
printf ' %q' "${ssh_options[@]}" "$instance"
printf ' ~/.ssh/id_ed25519.pub\n'
printf 'After adding the SSH config entry, connect with:\n'
printf '  ssh %q\n' "${instance#*:}"
