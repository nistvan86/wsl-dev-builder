#!/usr/bin/python3
"""Create an instance-local preview identity and pin the sish host key."""
import argparse
from ipaddress import IPv4Address
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("host", type=IPv4Address, help="sish SSH address on the instance network")
    parser.add_argument("--port", type=int, default=2222, help="sish SSH port (default: 2222)")
    args = parser.parse_args()
    if not 1 <= args.port <= 65535:
        parser.error("SSH port must be between 1 and 65535")
    public_key = sys.stdin.readline().split()
    if len(public_key) < 2 or public_key[0] != "ssh-ed25519":
        parser.error("supply the sish Ed25519 host public key on stdin")

    os.umask(0o077)
    directory = Path.home() / ".ssh"
    directory.mkdir(exist_ok=True)
    identity = directory / "preview_ed25519"
    config = directory / "preview.conf"
    known_hosts = directory / "preview_known_hosts"
    remote_port = directory / "preview-port"
    for path in (identity, identity.with_suffix(".pub"), config, known_hosts, remote_port):
        if path.exists() or path.is_symlink():
            parser.error(f"{path} already exists. Use the existing profile or move it aside first.")

    with tempfile.TemporaryDirectory(dir=directory) as temporary:
        staging = Path(temporary)
        pin = staging / known_hosts.name
        pin.write_text(f"[{args.host}]:{args.port} {' '.join(public_key[:2])}\n")
        subprocess.run(["ssh-keygen", "-l", "-f", pin], stdout=subprocess.DEVNULL, check=True)
        key = staging / identity.name
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key,
                        "-C", "preview"], check=True)
        (staging / remote_port.name).write_text("0\n")
        (staging / config.name).write_text(f"""Host preview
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
""")
        for path in (identity, identity.with_suffix(".pub"), known_hosts, remote_port, config):
            os.link(staging / path.name, path)
    sys.stdout.write(identity.with_suffix(".pub").read_text())


if __name__ == "__main__":
    try:
        main()
    except (OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"preview-setup: {error}")
