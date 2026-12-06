#!/usr/bin/env bash
set -Eeuo pipefail

version=$(runuser -u ubuntu -- env HOME=/home/ubuntu bash -ic '
  set -e
  cd "$HOME"
  selector=${1:-latest}
  [[ "$selector" == latest || "$selector" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  version=$(npm view "pnpm@$selector" version)
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  npm install --global "pnpm@$version" >&2
  [[ "$(pnpm --version)" == "$version" ]]
  printf "%s\n" "$version"
' bash "${1:-}")
if [[ -n "${WSL_DEV_BUILDER_RESOLVED_VERSION_FILE:-}" ]]; then
  printf '%s\n' "$version" > "$WSL_DEV_BUILDER_RESOLVED_VERSION_FILE"
fi
