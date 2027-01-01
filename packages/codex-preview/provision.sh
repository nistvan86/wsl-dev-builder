#!/usr/bin/env bash
set -Eeuo pipefail

[[ -z "${1:-}" ]] || { printf '[codex-preview] Uses the bundled skill\n' >&2; exit 1; }
module_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
bash "$module_dir/../codex/install-skill.sh" preview \
  'Before starting a service for the user to open, inspect, review or test, read and apply the host `preview` skill, even when another tool supplies the command. Keep this host convention out of project specifications, documentation, instructions, scripts, configuration and CI.' \
  "$module_dir/preview/SKILL.md"
