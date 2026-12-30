# Shared by the root installer and uninstaller.
install_dir=/usr/local/lib/wsl-dev-builder/preview
unit=/usr/local/lib/systemd/user/preview.service
wants=/home/ubuntu/.config/systemd/user/default.target.wants
linger=/var/lib/systemd/linger/ubuntu

as_ubuntu() {
  runuser -u ubuntu -- env -i HOME=/home/ubuntu PATH=/usr/local/bin:/usr/bin:/bin \
    XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus "$@"
}

userctl() {
  as_ubuntu systemctl --user "$@"
}

# A user unit with the same name can shadow the packaged service.
check_unit() {
  local fragment
  fragment=$(userctl show -p FragmentPath --value preview.service)
  [[ "$fragment" == "$unit" ]] || {
    printf '[preview] Expected %s, found %s. Check systemctl --user cat preview.service\n' \
      "$unit" "${fragment:-no unit}" >&2
    exit 1
  }
}
