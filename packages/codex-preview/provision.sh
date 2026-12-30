#!/usr/bin/env bash
set -Eeuo pipefail

[[ -z "${1:-}" ]] || { printf '[codex-preview] Uses the bundled skill\n' >&2; exit 1; }
module_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
skill_dir=/home/ubuntu/.agents/skills/preview
runuser -u ubuntu -- mkdir -p "$skill_dir"
runuser -u ubuntu -- sh -c '
  set -eu
  target=$1
  temporary=$(mktemp "$target/.SKILL.XXXXXX")
  trap '\''rm -f -- "$temporary"'\'' EXIT
  cat > "$temporary"
  chmod 0644 "$temporary"
  mv -fT -- "$temporary" "$target/SKILL.md"
' sh "$skill_dir" < "$module_dir/preview/SKILL.md"
runuser -u ubuntu -- cmp -s - "$skill_dir/SKILL.md" < "$module_dir/preview/SKILL.md"
