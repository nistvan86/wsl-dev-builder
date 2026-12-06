#!/usr/bin/env bash
set -Eeuo pipefail

CONFIG_DIR="${1:-}"
BASE_UTILITIES_FILE="${2:-}"
SELECTED_PACKAGES_FILE="${3:-}"
PACKAGES_DIR="${4:-}"
WINDOWS_INTEROP_MODE="${5:-disabled}"
WINDOWS_SCRATCH_MODE="${6:-disabled}"
IMAGE_PLATFORM="${7:-wsl}"

log() { printf '[provision] %s\n' "$*"; }
die() { printf '[provision] ERROR: %s\n' "$*" >&2; exit 1; }
is_wsl_environment() { grep -qiE 'microsoft|wsl' /proc/sys/kernel/osrelease /proc/version 2>/dev/null; }

[[ "$(id -u)" == 0 ]] || die 'must run as root'
command -v apt-get >/dev/null || die 'apt-get is unavailable'
[[ -d "$CONFIG_DIR" ]] || die 'configuration directory is required'
[[ -f "$BASE_UTILITIES_FILE" ]] || die 'base utilities file is required'
[[ -f "$SELECTED_PACKAGES_FILE" ]] || die 'selected packages file is required'
[[ -d "$PACKAGES_DIR" ]] || die 'packages directory is required'
[[ "$WINDOWS_INTEROP_MODE" == disabled || "$WINDOWS_INTEROP_MODE" == enabled ]] || die 'Windows interop mode must be enabled or disabled'
[[ "$WINDOWS_SCRATCH_MODE" == disabled || "$WINDOWS_SCRATCH_MODE" == enabled ]] || die 'Windows scratch mode must be enabled or disabled'
[[ "$WINDOWS_SCRATCH_MODE" == disabled || "$WINDOWS_INTEROP_MODE" == enabled ]] || die 'Windows scratch requires interop'
[[ "$IMAGE_PLATFORM" == wsl || "$IMAGE_PLATFORM" == incus ]] || die 'image platform must be wsl or incus'
if [[ "$IMAGE_PLATFORM" == incus ]]; then
  [[ "$WINDOWS_INTEROP_MODE" == disabled && "$WINDOWS_SCRATCH_MODE" == disabled ]] || die 'Windows integration requires WSL'
fi
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a

read_list_file() {
  local file="$1" item
  while IFS= read -r item || [[ -n "$item" ]]; do
    item="${item%%#*}"
    item="${item//[$'\t\r ']/}"
    [[ -n "$item" ]] && printf '%s\n' "$item"
  done < "$file"
}

parse_package_spec() {
  local spec="$1"
  if [[ "$spec" =~ ^([a-z0-9][a-z0-9-]*)(:([A-Za-z0-9][A-Za-z0-9._+-]*))?$ ]]; then
    PACKAGE_NAME="${BASH_REMATCH[1]}"
    PACKAGE_VERSION="${BASH_REMATCH[3]:-}"
  else
    die "invalid package spec: $spec"
  fi
}

mapfile -t BASE_UTILITIES < <(read_list_file "$BASE_UTILITIES_FILE")
(( ${#BASE_UTILITIES[@]} > 0 )) || die 'at least one base utility is required'
for system_package in "${BASE_UTILITIES[@]}"; do
  [[ "$system_package" =~ ^[A-Za-z0-9.+:-]+$ ]] || die "invalid base utility package: $system_package"
done

# Resolve module dependencies depth-first. A module can supply newline-delimited
# dependencies.txt, system-packages.txt, and required-tools.txt plus optional
# provision.sh and onboard.sh contributors. Package specs use module[:version].
declare -A PACKAGE_STATE=()
declare -A PACKAGE_VERSIONS=()
declare -a RESOLVED_PACKAGES=()
declare -a MODULE_SYSTEM_PACKAGES=()
declare -a REQUIRED_TOOLS=()

add_unique() {
  local item="$1" existing
  shift
  for existing in "$@"; do [[ "$existing" == "$item" ]] && return; done
  return 1
}

append_unique_system_package() {
  local item="$1"
  [[ "$item" =~ ^[A-Za-z0-9.+:-]+$ ]] || die "invalid module system package: $item"
  if ! add_unique "$item" "${MODULE_SYSTEM_PACKAGES[@]}"; then MODULE_SYSTEM_PACKAGES+=("$item"); fi
}

append_unique_required_tool() {
  local item="$1"
  [[ "$item" =~ ^[A-Za-z0-9._+-]+$ ]] || die "invalid required tool: $item"
  if ! add_unique "$item" "${REQUIRED_TOOLS[@]}"; then REQUIRED_TOOLS+=("$item"); fi
}

resolve_package() {
  local spec="$1" package version dependency file
  parse_package_spec "$spec"
  package="$PACKAGE_NAME"
  version="$PACKAGE_VERSION"
  case "${PACKAGE_STATE[$package]:-}" in
    done|visiting)
      existing_version="${PACKAGE_VERSIONS[$package]:-}"
      if [[ -n "$version" && -z "$existing_version" && "${PACKAGE_STATE[$package]}" == done ]]; then
        PACKAGE_VERSIONS["$package"]="$version"
        for index in "${!RESOLVED_PACKAGES[@]}"; do
          if [[ "${RESOLVED_PACKAGES[$index]}" == "$package" ]]; then RESOLVED_PACKAGES[$index]="$package:$version"; fi
        done
        return
      fi
      if [[ -n "$version" && -n "$existing_version" && "$existing_version" != "$version" ]]; then
        die "conflicting versions requested for package $package: '${existing_version:-latest}' and '${version:-latest}'"
      fi
      if [[ "${PACKAGE_STATE[$package]}" == done ]]; then return; fi
      die "package dependency cycle includes: $spec"
      ;;
  esac
  [[ -d "$PACKAGES_DIR/$package" ]] || die "unknown package module: $package"
  PACKAGE_STATE["$package"]=visiting
  PACKAGE_VERSIONS["$package"]="$version"

  file="$PACKAGES_DIR/$package/dependencies.txt"
  if [[ -f "$file" ]]; then
    while IFS= read -r dependency; do resolve_package "$dependency"; done < <(read_list_file "$file")
  fi

  file="$PACKAGES_DIR/$package/system-packages.txt"
  if [[ -f "$file" ]]; then
    while IFS= read -r dependency; do append_unique_system_package "$dependency"; done < <(read_list_file "$file")
  fi

  file="$PACKAGES_DIR/$package/required-tools.txt"
  if [[ -f "$file" ]]; then
    while IFS= read -r dependency; do append_unique_required_tool "$dependency"; done < <(read_list_file "$file")
  fi

  PACKAGE_STATE["$package"]=done
  RESOLVED_PACKAGES+=("$spec")
}

while IFS= read -r package; do resolve_package "$package"; done < <(read_list_file "$SELECTED_PACKAGES_FILE")

if [[ "${PACKAGE_STATE[openssh-server]:-}" == done ]]; then
  [[ "$IMAGE_PLATFORM" == incus ]] || die 'the openssh-server module currently requires Incus'
  # Disable socket and service startup before APT runs the package post-install script.
  systemctl --root=/ mask ssh.service ssh.socket
fi

log 'selected package modules:' "${RESOLVED_PACKAGES[*]:-none}"
log 'updating package indexes'; apt-get update
log 'upgrading the base image'; apt-get -y upgrade
if [[ "$IMAGE_PLATFORM" == wsl ]]; then
  command -v unminimize >/dev/null || die 'unminimize is unavailable in the supplied Ubuntu base image'
  log 'unminimizing Ubuntu'
  set +o pipefail; printf 'y\n' | unminimize; unminimize_status=${PIPESTATUS[1]}; set -o pipefail
  (( unminimize_status == 0 )) || die "unminimize failed with status $unminimize_status"
fi

CORE_SYSTEM_PACKAGES=(locales systemd systemd-sysv libpam-systemd dbus ca-certificates apt-utils)
BUILD_AUDIT_PACKAGES=(libcap2-bin)
log 'installing base utilities and module system dependencies'
apt-get install -y --no-install-recommends "${CORE_SYSTEM_PACKAGES[@]}" "${BUILD_AUDIT_PACKAGES[@]}" "${BASE_UTILITIES[@]}" "${MODULE_SYSTEM_PACKAGES[@]}"

log 'configuring locale'
if [[ -f /etc/locale.gen ]]; then sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen; locale-gen en_US.UTF-8; fi
update-locale LANG=en_US.UTF-8

FORBIDDEN_GROUPS=(sudo wheel docker lxd disk libvirt kvm)
if [[ "$IMAGE_PLATFORM" == incus ]]; then
  FORBIDDEN_GROUPS+=(incus incus-admin)
  if ! getent passwd ubuntu >/dev/null; then
    useradd --create-home --uid 1000 --user-group --shell /bin/bash ubuntu
  fi
  if dpkg-query -W -f='${Status}' sudo 2>/dev/null | grep -q 'install ok installed'; then
    SUDO_FORCE_REMOVE=yes apt-get purge -y sudo
  fi
fi
getent passwd ubuntu >/dev/null || die 'required user ubuntu is missing'
ubuntu_uid=$(id -u ubuntu); ubuntu_gid=$(id -g ubuntu)
[[ "$ubuntu_uid" == 1000 && "$ubuntu_gid" == 1000 ]] || die 'ubuntu must have UID/GID 1000'
getent group ubuntu >/dev/null || die 'required group ubuntu is missing'
for forbidden_group in "${FORBIDDEN_GROUPS[@]}"; do
  if id -nG ubuntu | tr ' ' '\n' | grep -Fxq "$forbidden_group"; then
    gpasswd -d ubuntu "$forbidden_group" >/dev/null || die "failed to remove ubuntu from forbidden group: $forbidden_group"
  fi
done
for forbidden_group in "${FORBIDDEN_GROUPS[@]}"; do
  if id -nG ubuntu | tr ' ' '\n' | grep -Fxq "$forbidden_group"; then die "ubuntu is a member of forbidden group: $forbidden_group"; fi
done
passwd -l root >/dev/null || die 'failed to lock root password'
passwd -l ubuntu >/dev/null || die 'failed to lock ubuntu password'

if [[ "$IMAGE_PLATFORM" == wsl ]] && is_wsl_environment; then
  log 'configuring WSL-aware ubuntu prompt'
  runuser -u ubuntu -- env HOME=/home/ubuntu bash -c '
    set -Eeuo pipefail
    if ! grep -Fq "# wsl-dev-builder runtime WSL prompt" "$HOME/.bashrc"; then
      cat >> "$HOME/.bashrc" <<'"'"'EOF'"'"'

# wsl-dev-builder runtime WSL prompt
export PS1="\[\e]0;\u@\${WSL_DISTRO_NAME}: \w\a\]\[\033[01;32m\]\u@\${WSL_DISTRO_NAME}\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$"
EOF
    fi
  '
fi

install -d -o root -g root -m 0755 /usr/local/lib/wsl-dev-builder
for index in "${!RESOLVED_PACKAGES[@]}"; do
  spec="${RESOLVED_PACKAGES[$index]}"
  parse_package_spec "$spec"
  package="$PACKAGE_NAME"
  version="$PACKAGE_VERSION"
  contributor="$PACKAGES_DIR/$package/provision.sh"
  resolved_version_file="/usr/local/lib/wsl-dev-builder/.resolved-version-$package"
  rm -f "$resolved_version_file"
  if [[ -f "$contributor" ]]; then
    log "running provision contributor: $spec"
    WSL_DEV_BUILDER_RESOLVED_VERSION_FILE="$resolved_version_file" bash "$contributor" "$version"
    if [[ -s "$resolved_version_file" ]]; then
      resolved_version=$(tr -d '[:space:]' < "$resolved_version_file")
      [[ "$resolved_version" =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || die "invalid resolved version for package $package: $resolved_version"
      version="$resolved_version"
    fi
  fi
  if [[ -n "$version" ]]; then RESOLVED_PACKAGES[$index]="$package:$version"; fi
done

install -d -o root -g root -m 0755 /usr/local/lib/wsl-dev-builder/onboard.d
install -d -o root -g root -m 0755 /usr/local/lib/wsl-dev-builder/onboard-init.d
: > /usr/local/lib/wsl-dev-builder/required-tools.txt
for spec in "${RESOLVED_PACKAGES[@]}"; do
  parse_package_spec "$spec"
  package="$PACKAGE_NAME"
  contributor="$PACKAGES_DIR/$package/onboard.sh"
  if [[ -f "$contributor" ]]; then
    install -o root -g root -m 0755 "$contributor" "/usr/local/lib/wsl-dev-builder/onboard.d/$package.sh"
  fi
  initializer="$PACKAGES_DIR/$package/onboard-init.sh"
  if [[ -f "$initializer" ]]; then
    install -o root -g root -m 0755 "$initializer" "/usr/local/lib/wsl-dev-builder/onboard-init.d/$package.sh"
  fi
done
for tool in "${REQUIRED_TOOLS[@]}"; do printf '%s\n' "$tool"; done > /usr/local/lib/wsl-dev-builder/required-tools.txt
rm -f /usr/local/lib/wsl-dev-builder/.resolved-version-*

log 'auditing and stripping SUID/SGID runtime files'
suid_sgid_files=()
while IFS= read -r -d '' file; do suid_sgid_files+=("$file"); done < <(find / -xdev -type f \( -perm -4000 -o -perm -2000 \) -print0)
printf '[provision] SUID/SGID files selected for stripping: %d\n' "${#suid_sgid_files[@]}"
if (( ${#suid_sgid_files[@]} > 0 )); then
  printf '[provision] stripping SUID/SGID: %s\n' "${suid_sgid_files[@]}"
  chmod u-s,g-s "${suid_sgid_files[@]}"
fi
if find / -xdev -type f \( -perm -4000 -o -perm -2000 \) -print -quit | grep -q .; then die 'SUID or SGID runtime file remains'; fi
log 'SUID/SGID stripping validation passed'

log 'auditing Linux file capabilities'
capability_roots=(/bin /sbin /usr /lib /lib64 /opt)
capability_audit=$(getcap -r "${capability_roots[@]}" 2>/dev/null || true)
printf '%s\n' "$capability_audit"
if printf '%s\n' "$capability_audit" | grep -Eiq 'cap_(sys_admin|dac_override|dac_read_search|sys_ptrace|sys_module|sys_rawio|setuid|setgid)'; then die 'high-risk Linux file capability detected'; fi
log 'removing build-only capability audit tooling'
if [[ "$IMAGE_PLATFORM" == incus ]]; then
  # Skip automatic removal of unrelated packages from the Incus base image.
  apt-get purge -y libcap2-bin
else
  apt-get purge -y --auto-remove libcap2-bin
fi

install -o root -g root -m 0755 "$CONFIG_DIR/isolation-runtime.sh" /usr/local/lib/wsl-dev-builder/isolation-runtime.sh
install -o root -g root -m 0755 "$CONFIG_DIR/onboard-agent-distro" /usr/local/bin/onboard-agent-distro
if [[ "$IMAGE_PLATFORM" == incus ]]; then
  # This background APT hook must not start a TTY password agent. On hosts
  # with stacked AppArmor labels, systemctl can hang waiting for that agent.
  esm_hook=/etc/apt/apt.conf.d/20apt-esm-hook.conf
  if [[ -f "$esm_hook" ]]; then
    sed -i 's/systemctl start --no-block apt-news\.service esm-cache\.service/systemctl start --no-block --no-ask-password apt-news.service esm-cache.service/' "$esm_hook"
  fi

  install -o root -g root -m 0644 "$CONFIG_DIR/incus-first-shell.sh" /usr/local/lib/wsl-dev-builder/incus-first-shell.sh
  runuser -u ubuntu -- env HOME=/home/ubuntu bash -c '
    hook=". /usr/local/lib/wsl-dev-builder/incus-first-shell.sh"
    if ! grep -Fxq "$hook" "$HOME/.bashrc"; then
      printf "\n%s\n" "$hook" >> "$HOME/.bashrc"
    fi
  '
fi

validate_isolation_config() {
  local section='' automount_enabled='' automount_fstab='' interop_enabled='' interop_path=''
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      "["*"]") section="$line" ;;
    esac
    case "$section:$line" in
      '[automount]:enabled=false') [[ -z "$automount_enabled" ]] || die 'duplicate DrvFs automount setting'; automount_enabled=false ;;
      '[automount]:enabled='*) die 'DrvFs automount must be disabled' ;;
      '[automount]:mountFsTab=false') [[ -z "$automount_fstab" ]] || die 'duplicate fstab setting'; automount_fstab=false ;;
      '[automount]:mountFsTab='*) die 'fstab processing must be disabled' ;;
      '[interop]:enabled=false') [[ -z "$interop_enabled" ]] || die 'duplicate Windows interop setting'; interop_enabled=disabled ;;
      '[interop]:enabled=true') [[ -z "$interop_enabled" ]] || die 'duplicate Windows interop setting'; interop_enabled=enabled ;;
      '[interop]:enabled='*) die 'invalid Windows interop setting' ;;
      '[interop]:appendWindowsPath=false') [[ -z "$interop_path" ]] || die 'duplicate Windows PATH setting'; interop_path=false ;;
      '[interop]:appendWindowsPath='*) die 'Windows PATH injection must be disabled' ;;
    esac
  done < /etc/wsl.conf
  [[ "$automount_enabled" == false && "$automount_fstab" == false && "$interop_enabled" == "$WINDOWS_INTEROP_MODE" && "$interop_path" == false ]] || die '/etc/wsl.conf does not match the requested isolation and Windows interop policy'
  if [[ "$WINDOWS_SCRATCH_MODE" == enabled ]]; then
    grep -Fxq 'command=/usr/local/lib/wsl-dev-builder/mount-windows-scratch.sh' /etc/wsl.conf || die 'Windows scratch boot command is missing'
  else
    ! grep -Eq '^command=' /etc/wsl.conf || die 'unexpected WSL boot command'
  fi
}
if [[ "$IMAGE_PLATFORM" == wsl ]]; then
  log 'installing WSL configuration'
  install -o root -g root -m 0644 "$CONFIG_DIR/wsl.conf" /etc/wsl.conf
  install -o root -g root -m 0644 "$CONFIG_DIR/wsl-distribution.conf" /etc/wsl-distribution.conf
  if [[ "$WINDOWS_SCRATCH_MODE" == enabled ]]; then
    install -o root -g root -m 0755 "$CONFIG_DIR/mount-windows-scratch.sh" /usr/local/lib/wsl-dev-builder/mount-windows-scratch.sh
    install -o root -g root -m 0755 "$CONFIG_DIR/configure-windows-scratch.sh" /usr/local/lib/wsl-dev-builder/configure-windows-scratch.sh
    install -o root -g root -m 0644 /dev/null /usr/local/lib/wsl-dev-builder/windows-scratch-enabled
  fi
  validate_isolation_config
  for unit in systemd-resolved.service systemd-networkd.service NetworkManager.service systemd-tmpfiles-setup.service systemd-tmpfiles-clean.service systemd-tmpfiles-clean.timer systemd-tmpfiles-setup-dev-early.service systemd-tmpfiles-setup-dev.service tmp.mount; do ln -sfn /dev/null "/etc/systemd/system/$unit"; done
fi

log 'cleaning apt metadata'; rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*
log 'validating the provisioned image'
source /etc/os-release; [[ "${ID:-}" == ubuntu && "${VERSION_ID:-}" == 24.04 ]] || die 'image is not Ubuntu 24.04'
for system_package in "${CORE_SYSTEM_PACKAGES[@]}" "${BASE_UTILITIES[@]}" "${MODULE_SYSTEM_PACKAGES[@]}"; do
  dpkg-query -W -f='${Status}' "$system_package" 2>/dev/null | grep -q 'install ok installed' || die "package is not installed: $system_package"
done
! command -v getcap || die 'build-only getcap tooling remains installed'
command -v systemd >/dev/null; command -v systemctl >/dev/null
! command -v sudo || die 'sudo must not be installed'
for forbidden_group in "${FORBIDDEN_GROUPS[@]}"; do
  if id -nG ubuntu | tr ' ' '\n' | grep -Fxq "$forbidden_group"; then die "ubuntu is a member of forbidden group: $forbidden_group"; fi
done
[[ "$(passwd -S root | awk '{print $2}')" == L* ]] || die 'root password is not locked'
[[ "$(passwd -S ubuntu | awk '{print $2}')" == L* ]] || die 'ubuntu password is not locked'
if [[ "$IMAGE_PLATFORM" == wsl ]]; then
  [[ "$(stat -c '%u:%g:%a' /etc/wsl.conf)" == '0:0:644' ]] || die '/etc/wsl.conf has incorrect metadata'
  if [[ "$WINDOWS_SCRATCH_MODE" == enabled ]]; then
    [[ "$(stat -c '%u:%g:%a' /usr/local/lib/wsl-dev-builder/mount-windows-scratch.sh)" == '0:0:755' ]] || die 'Windows scratch mount helper has incorrect metadata'
    [[ "$(stat -c '%u:%g:%a' /usr/local/lib/wsl-dev-builder/configure-windows-scratch.sh)" == '0:0:755' ]] || die 'Windows scratch configuration helper has incorrect metadata'
    [[ ! -e /etc/wsl-dev-builder/windows-scratch-path ]] || die 'reusable image contains an instance-specific Windows path'
  fi
  [[ "$(stat -c '%u:%g:%a' /etc/wsl-distribution.conf)" == '0:0:644' ]] || die '/etc/wsl-distribution.conf has incorrect metadata'
  grep -Fxq '[oobe]' /etc/wsl-distribution.conf || die 'WSL OOBE section is missing'
  grep -Fxq 'command=/usr/local/bin/onboard-agent-distro' /etc/wsl-distribution.conf || die 'WSL onboarding OOBE command is missing'
else
  [[ ! -e /etc/wsl.conf && ! -e /etc/wsl-distribution.conf ]] || die 'Incus image contains WSL configuration'
fi
[[ -z "$(dpkg --audit)" ]] || die 'dpkg reports unfinished transactions'
manifest_directory=/usr/local/lib/wsl-dev-builder
printf '%s\n' "${RESOLVED_PACKAGES[@]}" > "$manifest_directory/image-modules.txt"
if [[ "$IMAGE_PLATFORM" == wsl ]] && is_wsl_environment; then grep -Fq WSL_DISTRO_NAME /home/ubuntu/.bashrc || die 'WSL prompt missing'; ! grep -Fq __wsl_dev_builder /home/ubuntu/.bashrc || die 'staging name leaked'; fi

if [[ "$0" == '/opt/wsl-dev-builder/provision.sh' && "$CONFIG_DIR" == '/opt/wsl-dev-builder/files' ]]; then
  rm -rf /opt/wsl-dev-builder
else
  log 'leaving externally supplied provisioning inputs intact'
fi
log 'provisioning and Linux-side validation succeeded'
