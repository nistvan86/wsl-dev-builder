#!/bin/bash
set -Eeo pipefail

tool=${0##*/}
case "$tool" in
  node|npm|npx) ;;
  *) printf 'Invoke this launcher as node, npm or npx\n' >&2; exit 1 ;;
esac

# NVM's shell functions expect unset variables to expand to empty strings.
export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
. "$NVM_DIR/nvm.sh" --no-use
node_path=$(nvm which default)
set -u
# A system alias could point straight back at this launcher.
[[ "$node_path" == "$NVM_DIR"/versions/node/*/bin/node ]] || {
  printf 'Expected an NVM-managed default, got %s\n' "$node_path" >&2
  exit 1
}
bin_dir=${node_path%/*}
export PATH="$bin_dir:$PATH"
exec "$bin_dir/$tool" "$@"
