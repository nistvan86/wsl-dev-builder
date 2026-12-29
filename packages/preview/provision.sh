#!/usr/bin/env bash
set -Eeuo pipefail

[[ -z "${1:-}" ]] || { printf '[preview] Uses the bundled wrapper\n' >&2; exit 1; }
module_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
install -o root -g root -m 0755 "$module_dir/preview.py" /usr/local/bin/preview
install -o root -g root -m 0755 "$module_dir/preview-setup.py" /usr/local/bin/preview-setup
runuser -u ubuntu -- /usr/local/bin/preview --help >/dev/null
runuser -u ubuntu -- /usr/local/bin/preview-setup --help >/dev/null
