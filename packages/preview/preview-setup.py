#!/usr/bin/python3
"""Start the preview daemon and configure an instance-local sish identity."""
import argparse
from ipaddress import IPv4Address
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def ensure_service():
    runtime = f"/run/user/{os.getuid()}"
    env = dict(os.environ, XDG_RUNTIME_DIR=runtime,
               DBUS_SESSION_BUS_ADDRESS=f"unix:path={runtime}/bus")
    try:
        linger = subprocess.check_output(
            ["loginctl", "show-user", "ubuntu", "-p", "Linger", "--value"],
            env=env, text=True).strip()
        if linger != "yes":
            sys.exit("preview-setup: ask the instance administrator to run loginctl enable-linger ubuntu")
        subprocess.run(["systemctl", "--user", "enable", "--now", "preview.service"],
                       env=env, stdout=subprocess.DEVNULL, check=True)
    except (OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"preview-setup: {error}. Check systemctl --user status preview.service "
                 "and journalctl --user -u preview.service. Ask the administrator to "
                 "verify systemd user services and loginctl enable-linger ubuntu.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("host", type=IPv4Address, help="sish SSH address on the instance network")
    parser.add_argument("--port", type=int, default=2222, help="sish SSH port (default: 2222)")
    args = parser.parse_args()
    if os.getuid() != 1000:
        parser.error("run preview-setup as ubuntu")
    if not 1 <= args.port <= 65535:
        parser.error("SSH port must be between 1 and 65535")
    public_key = sys.stdin.readline().split()
    if len(public_key) < 2 or public_key[0] != "ssh-ed25519":
        parser.error("supply the sish Ed25519 host public key on stdin")

    os.umask(0o077)
    directory = Path.home() / ".ssh"
    directory.mkdir(exist_ok=True)
    identity = directory / "preview_ed25519"
    public = identity.with_suffix(".pub")
    config = directory / "preview.conf"
    known_hosts = directory / "preview_known_hosts"
    remote_port = directory / "preview-port"
    paths = (identity, public, known_hosts, remote_port, config)
    pin = f"[{args.host}]:{args.port} {' '.join(public_key[:2])}\n"
    profile = f"""Host preview
    HostName {args.host}
    Port {args.port}
    User share
    IdentityFile ~/.ssh/preview_ed25519
    IdentitiesOnly yes
    UserKnownHostsFile ~/.ssh/preview_known_hosts
    StrictHostKeyChecking yes
    BatchMode yes
    ExitOnForwardFailure yes
    ConnectTimeout 5
    ServerAliveInterval 15
    ServerAliveCountMax 3
"""
    if any(path.exists() or path.is_symlink() for path in paths):
        if (not all(path.is_file() and not path.is_symlink() for path in paths)
                or config.read_text() != profile or known_hosts.read_text() != pin):
            parser.error("existing preview profile is incomplete or differs from this relay. "
                         "Check the profile and pinned host key before changing them.")
        actual = subprocess.check_output(["ssh-keygen", "-y", "-P", "", "-f", identity], text=True)
        if actual.split()[:2] != public.read_text().split()[:2]:
            parser.error("the existing preview identity and public key do not match")
        ensure_service()
    else:
        with tempfile.TemporaryDirectory(dir=directory) as temporary:
            staging = Path(temporary)
            (staging / known_hosts.name).write_text(pin)
            subprocess.run(["ssh-keygen", "-l", "-f", staging / known_hosts.name],
                           stdout=subprocess.DEVNULL, check=True)
            key = staging / identity.name
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key,
                            "-C", "preview"], check=True)
            (staging / remote_port.name).write_text("0\n")
            (staging / config.name).write_text(profile)
            ensure_service()
            for path in paths:
                os.link(staging / path.name, path)
    sys.stdout.write(public.read_text())


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"preview-setup: {error}")
