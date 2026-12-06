#!/usr/bin/env bash
set -Eeuo pipefail

version=$(runuser -u ubuntu -- env HOME=/home/ubuntu bash -ic '
  set -e
  cd "$HOME"
  selector=${1:-latest}
  [[ "$selector" == latest || "$selector" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  version=$(npm view "playwright@$selector" version)
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
  project_dir="$HOME/.local/share/wsl-dev-builder/playwright"
  mkdir -p "$project_dir" "$HOME/.local/bin"
  pnpm --dir "$project_dir" add --save-exact --ignore-scripts "playwright@$version" >&2
  ln -sfnT ../share/wsl-dev-builder/playwright/node_modules/playwright/cli.js "$HOME/.local/bin/playwright"
  pnpm exec playwright install chromium >&2
  screenshot=$(mktemp --suffix=.png)
  trap '\''rm -f -- "$screenshot"'\'' EXIT
  pnpm exec playwright screenshot --browser chromium about:blank "$screenshot" >&2
  test -s "$screenshot"
  printf "%s\n" "$version"
' bash "${1:-}")
if [[ -n "${WSL_DEV_BUILDER_RESOLVED_VERSION_FILE:-}" ]]; then
  printf '%s\n' "$version" > "$WSL_DEV_BUILDER_RESOLVED_VERSION_FILE"
fi
