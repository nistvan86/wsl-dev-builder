#!/usr/bin/env bash
set -Eeuo pipefail

[[ -z "${1:-}" ]] || { printf '[codex-preview] Uses the bundled skill\n' >&2; exit 1; }
module_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
skill_dir=/home/ubuntu/.agents/skills/preview
runuser -u ubuntu -- mkdir -p "$skill_dir"
install -o ubuntu -g ubuntu -m 0644 "$module_dir/preview/SKILL.md" "$skill_dir/SKILL.md"
runuser -u ubuntu -- test -r "$skill_dir/SKILL.md"
