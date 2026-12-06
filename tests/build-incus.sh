#!/usr/bin/env bash
set -Eeuo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
export INCUS_TEST_LOG="$scratch/calls"
export PATH="$scratch/bin:$PATH"
mkdir "$scratch/bin"
cat > "$scratch/bin/incus" <<'MOCK'
#!/usr/bin/env bash
set -Eeuo pipefail
args="$*"
printf '%s\n' "${args//$'\n'/ }" >> "$INCUS_TEST_LOG"
if [[ "$1" == --project=* ]]; then shift; fi
case "$1" in
  init) [[ "${INCUS_FAIL:-}" != init ]] || exit 12 ;;
  stop) [[ "${INCUS_FAIL:-}" != stop ]] || exit 13 ;;
  exec)
    if [[ "${*: -1}" == /usr/local/lib/wsl-dev-builder/image-modules.txt ]]; then
      printf 'nodejs:24.0.0\n'
    fi
    ;;
  file)
    archive=${@: -2:1}
    tar -xOf "$archive" selected-packages.txt > "$INCUS_TEST_LOG.packages"
    tar -xOf "$archive" base-utilities.txt > "$INCUS_TEST_LOG.utilities"
    ;;
  image)
    if [[ "$2" == export ]]; then
      [[ "${INCUS_FAIL:-}" != export ]] || exit 14
      tar -czf "$4/image.tar.gz" --files-from /dev/null
    elif [[ "$2" == alias && "$3" == list && "${INCUS_FAIL:-}" == rename ]]; then
      printf 'ubuntu-direct,fingerprint,CONTAINER,\n'
    elif [[ "$2" == alias && "$3" == rename && "${INCUS_FAIL:-}" == rename ]]; then
      [[ "$4" != local:wsl-dev-build-* ]] || exit 15
    fi
    ;;
esac
MOCK
chmod +x "$scratch/bin/incus"

builder="$root/build-incus.sh"
artifact="$scratch/dist/ubuntu-dev.tar.gz"
run_build() { "$builder" --output-dir "$scratch/dist" "$@" >/dev/null; }
assert_call() { grep -Eq -- "$1" "$INCUS_TEST_LOG"; }

run_build
test -s "$artifact"
assert_call '^project show local:default$'
assert_call '^--project=default init images:ubuntu/24.04 local:wsl-dev-build-'
diff -u <(printf '%s\n' github nodejs codex git-completion) "$INCUS_TEST_LOG.packages"
grep -Fxq openssh-client "$INCUS_TEST_LOG.utilities"
assert_call '^--project=default publish local:wsl-dev-build-.*build.modules=nodejs:24.0.0'
assert_call '^--project=default image delete local:wsl-dev-build-'
assert_call '^--project=default delete local:wsl-dev-build-'
if run_build 2>/dev/null; then exit 1; fi
rm -- "$artifact"

: > "$INCUS_TEST_LOG"
run_build --remote build-host --project agents --base-image noble --profile builder \
  --storage pool --network bridge --target member --package nodejs:24.0.0 --base-utility curl
assert_call '^project show build-host:agents$'
assert_call '^--project=agents init build-host:noble build-host:wsl-dev-build-.* --profile=builder --storage=pool --network=bridge --target=member '
assert_call '^--project=agents image export build-host:wsl-dev-build-'
if grep -Ev '^(project show build-host:agents$|--project=agents )' "$INCUS_TEST_LOG"; then exit 1; fi
diff -u <(printf 'nodejs:24.0.0\n') "$INCUS_TEST_LOG.packages"
diff -u <(printf 'curl\n') "$INCUS_TEST_LOG.utilities"
rm -- "$artifact"

for failure in init stop export; do
  : > "$INCUS_TEST_LOG"
  if INCUS_FAIL="$failure" run_build; then exit 1; fi
  test ! -e "$artifact"
  test -z "$(find "$scratch/dist" -mindepth 1 -print -quit)"
  case "$failure" in
    init) if assert_call ' delete '; then exit 1; fi ;;
    stop)
      if assert_call ' publish '; then exit 1; fi
      assert_call ' delete --force '
      ;;
    export) assert_call ' image delete '; assert_call ' delete --force ' ;;
  esac
done
printf 'Incus builder checks passed\n'

: > "$INCUS_TEST_LOG"
run_build --publish --image-name ubuntu-direct
assert_call '^--project=default image alias rename local:wsl-dev-build-.* ubuntu-direct$'
if assert_call 'image (export|delete)'; then exit 1; fi
test ! -e "$scratch/dist/ubuntu-direct.tar.gz"
: > "$INCUS_TEST_LOG"
if INCUS_FAIL=rename run_build --publish --replace-published --image-name ubuntu-direct; then exit 1; fi
assert_call '^--project=default image alias rename local:ubuntu-direct ubuntu-direct-before-wsl-dev-build-'
assert_call '^--project=default image alias rename local:ubuntu-direct-before-wsl-dev-build-.* ubuntu-direct$'
assert_call '^--project=default image delete local:wsl-dev-build-'
printf 'Direct Incus publishing checks passed\n'
