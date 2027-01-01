#!/usr/bin/env bash
set -Eeuo pipefail

cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export HOME="$work/home"
mkdir -p "$HOME/.codex" "$HOME/.nvm"
echo 'Keep existing guidance.' > "$HOME/.codex/AGENTS.md"

# Run the actual provisioners against a temporary home without root.
runuser() {
  [[ "$1 $2 $3" == '-u ubuntu --' ]] || return 1
  shift 3
  "$@"
}
export -f runuser
cat > "$HOME/.nvm/nvm.sh" <<'NVM'
[[ "$1" == --no-use ]]
nvm() {
  [[ "$*" == "which default" ]] || return 1
  cat "$NVM_DIR/default"
}
NVM
for version in v1 v2; do
  bin="$HOME/.nvm/versions/node/$version/bin"
  mkdir -p "$bin"
  cat > "$bin/node" <<'NODE'
#!/bin/bash
[[ "${PATH%%:*}" == "${0%/*}" ]] || exit 1
printf '%s\n' "$0" "$@"
NODE
  chmod +x "$bin/node"
  for tool in npm npx; do
    printf '#!/bin/bash\nexec node "${0##*/}" "$@"\n' > "$bin/$tool"
    chmod +x "$bin/$tool"
  done
done
echo "$HOME/.nvm/versions/node/v1/bin/node" > "$HOME/.nvm/default"
if bash packages/codex-node/provision.sh unknown 2>/dev/null; then exit 1; fi
bash packages/codex-node/provision.sh > "$work/versions"
[[ $(grep -Fxc "$HOME/.nvm/versions/node/v1/bin/node" "$work/versions") == 3 ]]
instructions="$HOME/.codex/AGENTS.md"
if grep -q preview "$instructions"; then exit 1; fi
bash packages/codex-preview/provision.sh
bash packages/codex-node/provision.sh >/dev/null
bash packages/codex-preview/provision.sh
grep -Fxq 'Keep existing guidance.' "$instructions"
for skill in local-node preview; do
  [[ $(grep -Fc "\`$skill\`" "$instructions") == 1 ]]
done
echo "$bin/node" > "$HOME/.nvm/default"
clean=(env -i HOME="$HOME" PATH="$HOME/.local/bin:/usr/bin:/bin")
[[ $("${clean[@]}" node --version) == "$bin/node"$'\n--version' ]]
for tool in npm npx; do
  [[ $("${clean[@]}" "$tool" 'two words' '*') == "$bin/node"$'\n'"$tool"$'\ntwo words\n*' ]]
done
echo "$HOME/.local/bin/node" > "$HOME/.nvm/default"
if timeout 3 "${clean[@]}" node 2>"$work/error"; then exit 1; fi
grep -q 'Expected an NVM-managed default' "$work/error"

unlink "$HOME/.local/bin/npm"
echo 'existing tool' > "$HOME/.local/bin/npm"
if bash packages/codex-node/provision.sh 2>"$work/error"; then exit 1; fi
grep -q 'Conflicting executable' "$work/error"
grep -Fxq 'existing tool' "$HOME/.local/bin/npm"
echo 'Codex Node launcher and skill checks passed'
