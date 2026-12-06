#!/usr/bin/env bash
set -Eeuo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
export HOME="$scratch/home"
mkdir "$HOME"
export TEST_CAPTURE="$scratch/capture"
export PATH="$scratch/bin:$PATH"
mkdir "$scratch/bin"
cat > "$scratch/bin/incus" <<'MOCK'
#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' "$@" > "$TEST_CAPTURE.args"
cat > "$TEST_CAPTURE.key"
MOCK
chmod +x "$scratch/bin/incus"
ssh-keygen -q -t ed25519 -N '' -f "$scratch/client"

"$root/enable-incus-ssh.sh" --project agents --hostname builder.example.test remote:builder "$scratch/client.pub" > "$scratch/entry"
printf '%s\n' --project=agents exec remote:builder --mode=non-interactive -- \
  /usr/local/lib/wsl-dev-builder/enable-ssh.sh | diff -u - "$TEST_CAPTURE.args"
cmp "$scratch/client.pub" "$TEST_CAPTURE.key"
grep -Fxq 'Host builder' "$scratch/entry"
grep -Fxq '    HostName builder.example.test' "$scratch/entry"
grep -Fxq "    IdentityFile \"$scratch/client\"" "$scratch/entry"
test ! -e "$HOME/.ssh/config"

printf -v setup '%q %q %q' "$root/enable-incus-ssh.sh" builder "$scratch/client.pub"
printf 'n\n' | script -qec "$setup" /dev/null > "$scratch/declined"
grep -Fq 'Append this entry' "$scratch/declined"
test ! -e "$HOME/.ssh/config"
printf 'y\n' | script -qec "$setup" /dev/null > "$scratch/accepted"
grep -Fxq '    HostName builder.incus' "$HOME/.ssh/config"
cp "$HOME/.ssh/config" "$scratch/saved-config"
script -qec "$setup" /dev/null </dev/null > "$scratch/duplicate"
grep -Fq 'already exists' "$scratch/duplicate"
cmp "$scratch/saved-config" "$HOME/.ssh/config"

rm -- "$TEST_CAPTURE.key"
if "$root/enable-incus-ssh.sh" builder "$scratch/client" 2>/dev/null; then exit 1; fi
test ! -e "$TEST_CAPTURE.key"

printf 'SSH key delivery checks passed\n'
