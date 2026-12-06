#!/usr/bin/env bash
set -Eeuo pipefail

die() { printf '[build-incus] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'HELP'
Usage: ./build-incus.sh [options]

Build a private Ubuntu 24.04 Incus container image.
  --image-name NAME       Archive basename or published alias (default ubuntu-dev)
  --publish               Keep the image on the Incus remote and skip archive export
  --replace-published     With --publish, move an existing alias to a backup name
  --output-dir DIRECTORY  Output directory relative to this script, or absolute (default dist)
  --base-image REF        Incus image reference (default images:ubuntu/24.04)
  --remote NAME           Configured destination remote (default local)
  --project NAME          Destination project (default default)
  --profile NAME          Staging profile, repeatable (default the project's default profile)
  --storage NAME          Staging storage pool override
  --network NAME          Staging network override
  --target NAME           Staging cluster member
  --package SPEC          Replace default modules with the given module[:version], repeatable
  --no-packages           Build without package modules
  --add-package SPEC      Add a module to the selection, repeatable
  --base-utility NAME     Replace default APT utilities, repeatable
  --add-base-utility NAME Add an APT utility, repeatable
  -h, --help              Show this help
HELP
}

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
image_name=ubuntu-dev
output_dir=dist
base_image=images:ubuntu/24.04
remote=local
project=default
placement=()
packages=()
added_packages=()
utilities=()
added_utilities=()
package_override=false
publish_only=false
replace_published=false

while (( $# )); do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --publish) publish_only=true; shift; continue ;;
    --replace-published) replace_published=true; shift; continue ;;
    --no-packages) packages=(); package_override=true; shift; continue ;;
    --image-name|--output-dir|--base-image|--remote|--project|--profile|--storage|--network|--target|--package|--add-package|--base-utility|--add-base-utility)
      [[ -n "${2:-}" && "$2" != --* ]] || die "$1 requires a value"
      ;;
    *) die "unknown option: $1" ;;
  esac
  case "$1" in
    --image-name) image_name=$2 ;;
    --output-dir) output_dir=$2 ;;
    --base-image) base_image=$2 ;;
    --remote) remote=$2 ;;
    --project) project=$2 ;;
    --profile|--storage|--network|--target) placement+=("$1=$2") ;;
    --package) packages+=("$2"); package_override=true ;;
    --add-package) added_packages+=("$2") ;;
    --base-utility) utilities+=("$2") ;;
    --add-base-utility) added_utilities+=("$2") ;;
  esac
  shift 2
done

[[ "$image_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || die 'invalid image name'
[[ "$remote" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || die 'invalid remote name'
[[ "$base_image" != -* && "$base_image" != *[[:space:]]* ]] || die 'invalid base image reference'
# An unqualified image is looked up on the destination remote.
if [[ "$base_image" != *:* ]]; then base_image="$remote:$base_image"; fi
if ! "$package_override"; then packages=(github nodejs codex git-completion); fi
if (( ${#utilities[@]} == 0 )); then
  utilities=(build-essential g++ git gh make mc wget curl pkg-config openssh-client htop)
fi
packages+=("${added_packages[@]}")
utilities+=("${added_utilities[@]}")
for spec in "${packages[@]}"; do
  [[ "$spec" =~ ^[a-z0-9][a-z0-9-]*(:[A-Za-z0-9][A-Za-z0-9._+-]*)?$ ]] || die "invalid package spec: $spec"
  [[ -d "$script_dir/packages/${spec%%:*}" ]] || die "unknown package module: $spec"
done
for utility in "${utilities[@]}"; do
  [[ "$utility" =~ ^[A-Za-z0-9][A-Za-z0-9.+:-]*$ ]] || die "invalid base utility package: $utility"
done

command -v incus >/dev/null || die 'install and configure the Incus CLI first'
incus_args=(incus --project="$project")
incus project show "$remote:$project" >/dev/null || die "cannot access Incus remote $remote (project $project)"

if "$publish_only"; then
  work_dir=$(mktemp -d -t .incus-build-XXXXXXXXXXXX)
else
  ! "$replace_published" || die '--replace-published requires --publish'
  if [[ "$output_dir" != /* ]]; then output_dir="$script_dir/$output_dir"; fi
  mkdir -p -- "$output_dir"
  artifact="$output_dir/$image_name.tar.gz"
  [[ ! -e "$artifact" && ! -L "$artifact" ]] || die "artifact already exists: $artifact"
  work_dir=$(mktemp -d -- "$output_dir/.incus-build-XXXXXXXXXXXX")
fi
instance_name="wsl-dev-build-${work_dir##*-}"
instance="$remote:$instance_name"
published_image="$remote:$instance_name"
created=false
published=false
backup_alias=

cleanup() {
  local status=$?
  trap - EXIT
  if [[ -n "$backup_alias" ]]; then
    "${incus_args[@]}" image alias rename "$remote:$backup_alias" "$image_name" || {
      printf '[build-incus] Could not restore old alias; it is available as %s:%s\n' "$remote" "$backup_alias" >&2
      status=1
    }
  fi
  if "$published"; then
    "${incus_args[@]}" image delete "$published_image" || { printf '[build-incus] Could not delete %s in project %s\n' "$published_image" "$project" >&2; status=1; }
  fi
  if "$created"; then
    "${incus_args[@]}" delete --force "$instance" || { printf '[build-incus] Could not delete %s in project %s\n' "$instance" "$project" >&2; status=1; }
  fi
  rm -rf -- "$work_dir" || status=1
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

guest_dir=/opt/wsl-dev-builder
printf '%s\n' "${utilities[@]}" > "$work_dir/base-utilities.txt"
printf '%s\n' "${packages[@]}" > "$work_dir/selected-packages.txt"
tar -cf "$work_dir/inputs.tar" -C "$script_dir" files packages \
    -C "$work_dir" base-utilities.txt selected-packages.txt

"${incus_args[@]}" init "$base_image" "$instance" "${placement[@]}" \
  --config security.privileged=false --config security.guestapi=false
created=true
"${incus_args[@]}" start "$instance"
"${incus_args[@]}" exec "$instance" --mode=non-interactive --disable-stdin -- mkdir -m 0755 "$guest_dir"
"${incus_args[@]}" file push --uid=0 --gid=0 --mode=0600 "$work_dir/inputs.tar" "$instance$guest_dir/inputs.tar"
"${incus_args[@]}" exec "$instance" --mode=non-interactive --disable-stdin -- tar -xf "$guest_dir/inputs.tar" -C "$guest_dir"
"${incus_args[@]}" exec "$instance" --mode=non-interactive --disable-stdin --cwd=/ -- bash "$guest_dir/files/provision.sh" \
  "$guest_dir/files" "$guest_dir/base-utilities.txt" "$guest_dir/selected-packages.txt" "$guest_dir/packages" disabled disabled incus
"${incus_args[@]}" exec "$instance" --mode=non-interactive --disable-stdin -- rm -rf -- "$guest_dir"

guest_root=("${incus_args[@]}" exec "$instance" --mode=non-interactive --disable-stdin)
guest_ubuntu=("${guest_root[@]}" --user=1000 --group=1000 --cwd=/home/ubuntu --env=HOME=/home/ubuntu)
"${guest_root[@]}" -- bash -c 'test "$(ps -p 1 -o comm=)" = systemd'
"${guest_ubuntu[@]}" -- /usr/local/lib/wsl-dev-builder/isolation-runtime.sh incus
"${guest_ubuntu[@]}" -- bash -ic 'set -e; while IFS= read -r tool; do
  if [[ -n "$tool" ]]; then command -v "$tool"; fi
done < /usr/local/lib/wsl-dev-builder/required-tools.txt'
resolved_modules=$("${guest_root[@]}" -- cat /usr/local/lib/wsl-dev-builder/image-modules.txt)

# Let systemd assign an independent machine ID when the exported image boots.
"${guest_root[@]}" -- truncate -s 0 /etc/machine-id

"${incus_args[@]}" stop "$instance" --timeout=60
"${incus_args[@]}" publish "$instance" --alias "$instance_name" --compression=gzip \
  "description=Ubuntu 24.04 development image ($image_name)" \
  "build.id=$instance_name" "build.base=$base_image" \
  "build.modules=${resolved_modules//$'\n'/,}" "build.base_utilities=${utilities[*]}"
published=true

if "$publish_only"; then
  "${incus_args[@]}" delete "$instance"
  created=false
  if "$replace_published"; then
    aliases=$("${incus_args[@]}" image alias list "$remote:" "$image_name" --format=csv)
    if awk -F, -v name="$image_name" '$1 == name { found=1 } END { exit !found }' <<< "$aliases"; then
      previous_alias="$image_name-before-$instance_name"
      "${incus_args[@]}" image alias rename "$remote:$image_name" "$previous_alias"
      backup_alias=$previous_alias
    fi
  fi
  "${incus_args[@]}" image alias rename "$published_image" "$image_name"
  published=false
  if [[ -n "$backup_alias" ]]; then
    printf '[build-incus] Previous image alias: %s:%s\n' "$remote" "$backup_alias"
    backup_alias=
  fi
  printf '[build-incus] Published %s:%s in project %s\n' "$remote" "$image_name" "$project"
  exit 0
fi

mkdir -- "$work_dir/export"
"${incus_args[@]}" image export "$published_image" "$work_dir/export"
shopt -s nullglob
exports=("$work_dir/export/"*)
(( ${#exports[@]} == 1 )) && [[ -s "${exports[0]}" ]] || die 'expected one non-empty unified Incus image'
tar -tzf "${exports[0]}" >/dev/null

"${incus_args[@]}" image delete "$published_image"
published=false
"${incus_args[@]}" delete "$instance"
created=false
# The temporary directory is on the output filesystem, so this publishes
# atomically and fails if another build has already created the destination.
ln -T -- "${exports[0]}" "$artifact"
printf '[build-incus] Exported %s\n' "$artifact"
