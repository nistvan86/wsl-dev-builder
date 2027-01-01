#!/usr/bin/env bash
set -Eeuo pipefail

[[ -z "${1:-}" ]] || { printf '[codex-node] Uses the bundled launchers and skill\n' >&2; exit 1; }
module_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

runuser -u ubuntu -- bash -c '
  set -Eeuo pipefail
  mkdir -p "$HOME/.local/bin"
  cd "$HOME/.local/bin"
  for tool in node npm npx; do
    if [[ -e "$tool" || -L "$tool" ]] && [[ $(readlink "$tool") != nvm-default-exec ]]; then
      printf "[codex-node] Conflicting executable: %s/%s\n" "$PWD" "$tool" >&2
      exit 1
    fi
  done
  temporary=$(mktemp .nvm-default-exec.XXXXXX)
  trap '\''rm -f -- "$temporary"'\'' EXIT
  cat > "$temporary"
  chmod 0755 "$temporary"
  mv -fT -- "$temporary" nvm-default-exec
  for tool in node npm npx; do
    ln -sfnT nvm-default-exec "$tool"
    env -i HOME="$HOME" PATH="$PWD:/usr/bin:/bin" "$tool" --version
  done
' < "$module_dir/nvm-default-exec.sh"

bash "$module_dir/../codex/install-skill.sh" local-node \
  'Before running Node.js, npm, npx or Node-based project tools on this host, read and apply the host `local-node` skill. Keep these execution preferences out of project specifications, documentation, instructions, scripts, configuration and CI.' \
  "$module_dir/local-node/SKILL.md"
