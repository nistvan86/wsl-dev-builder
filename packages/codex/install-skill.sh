#!/usr/bin/env bash
set -Eeuo pipefail

# Read the staged skill as root, but make all home directory changes as ubuntu.
skill=$1
instruction=$2
runuser -u ubuntu -- bash -c '
  set -Eeuo pipefail
  target="$HOME/.agents/skills/$1"
  mkdir -p "$target" "$HOME/.codex"
  temporary=$(mktemp "$target/.SKILL.XXXXXX")
  trap '\''rm -f -- "$temporary"'\'' EXIT
  cat > "$temporary"
  chmod 0644 "$temporary"
  mv -fT -- "$temporary" "$target/SKILL.md"

  instructions="$HOME/.codex/AGENTS.md"
  if [[ ! -e "$instructions" ]] || ! grep -Fxq -- "$2" "$instructions"; then
    printf "\n%s\n" "$2" >> "$instructions"
  fi
  grep -Fxq -- "$2" "$instructions"
' bash "$skill" "$instruction" < "$3"
runuser -u ubuntu -- bash -c 'cmp -s - "$HOME/.agents/skills/$1/SKILL.md"' bash "$skill" < "$3"
