#!/usr/bin/python3
"""Run a command for the lifetime of a sish preview."""
import argparse
import ctypes
import fcntl
import json
import os
from pathlib import Path
import pty
import select
import signal
import subprocess
import sys
import termios
import time
import tty

PROFILE = Path.home() / ".ssh"
PR_SET_PDEATHSIG = 1


def start_tunnel(ssh):
    parent = os.getpid()
    libc = ctypes.CDLL(None, use_errno=True)
    # A private controlling terminal gives SSH a hangup when the wrapper
    # disappears, even in containers that deny process-to-process signals.
    master, slave = pty.openpty()

    def prepare_child():
        # This wrapper is single-threaded. Arm the signal before exec and
        # check for reparenting during the gap between fork and prctl.
        if libc.prctl(PR_SET_PDEATHSIG, signal.SIGKILL, 0, 0, 0) != 0:
            raise OSError(ctypes.get_errno(), "cannot set parent-death signal")
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
        os.close(slave)
        if os.getppid() != parent:
            os._exit(1)

    try:
        tunnel = subprocess.Popen(ssh, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  start_new_session=True, pass_fds=(slave,),
                                  preexec_fn=prepare_child)
    except BaseException:
        os.close(master)
        raise
    finally:
        os.close(slave)
    return tunnel, master


def stop_tunnel(tunnel, master):
    # A second interrupt must not cut short cleanup or replace the app status.
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, signal.SIG_IGN)

    def attempt(action, *args):
        try:
            action(*args)
        except (BrokenPipeError, ProcessLookupError):
            pass
        except (OSError, ValueError) as error:
            print(f"preview: SSH cleanup: {error}", file=sys.stderr)

    def exited(timeout):
        try:
            tunnel.wait(timeout=timeout)
            return True
        except subprocess.TimeoutExpired:
            return False
        except OSError as error:
            print(f"preview: SSH wait: {error}", file=sys.stderr)
            return False

    # Preserve sish's in-band Ctrl+C shutdown and independently close stdin
    # even if the SSH process has already closed its end of the pipe.
    attempt(tunnel.stdin.write, b"\x03")
    attempt(tunnel.stdin.close)
    if not exited(5):
        attempt(tunnel.terminate)
        if not exited(1):
            attempt(tunnel.kill)
    attempt(os.close, master)
    if not exited(1):
        print("preview: SSH did not exit after cleanup", file=sys.stderr)
    attempt(tunnel.stdout.close)


def endpoint(tunnel, protocol):
    deadline = time.monotonic() + 10
    pending = b""
    while True:
        ready, _, _ = select.select([tunnel.stdout], [], [], max(0, deadline - time.monotonic()))
        if not ready:
            raise TimeoutError("timed out waiting for sish")
        chunk = os.read(tunnel.stdout.fileno(), 8192)
        if not chunk:
            raise RuntimeError("SSH exited before announcing a tunnel")
        pending += chunk
        while b"\n" in pending:
            line, pending = pending.split(b"\n", 1)
            try:
                event = json.loads(line)
            except ValueError:
                continue
            if event.get("msg") == "forwarding started":
                if event.get("url"):
                    url = event["url"]
                    if protocol is None:
                        return url
                    return protocol + "://" + url.split("://", 1)[1]
                if event.get("forwardingType") == "TCP":
                    return (protocol or "http") + "://" + event["addr"]


def run_app(command, url, tunnel):
    interactive = os.isatty(0) and os.isatty(1)
    if interactive:
        settings = termios.tcgetattr(0)
        size = termios.tcgetwinsize(0)
    # A controlling terminal lets us hang up the app even when AppArmor
    # denies kill(2). Preserve the original streams for noninteractive runs.
    streams = [] if interactive else [os.dup(fd) for fd in range(3)]
    pid, master = pty.fork()
    if pid == 0:
        try:
            for fd, original in enumerate(streams):
                os.dup2(original, fd)
                os.close(original)
            os.environ["PREVIEW_URL"] = url
            os.execvp(command[0], command)
        except OSError as error:
            print(f"preview: {error}", file=sys.stderr)
            os._exit(127)
    for fd in streams:
        os.close(fd)
    app = os.pidfd_open(pid)
    sources = [app, tunnel.stdout]
    try:
        if interactive:
            termios.tcsetwinsize(master, size)
            tty.setraw(0)
            sources.extend([0, master])
        while True:
            ready, _, _ = select.select(sources, [], [])
            if app in ready:
                status = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
                return status if status >= 0 else 128 - status
            if tunnel.stdout in ready and not os.read(tunnel.stdout.fileno(), 8192):
                raise RuntimeError("tunnel disconnected")
            if 0 in ready:
                data = os.read(0, 8192)
                if data:
                    os.write(master, data)
                else:
                    sources.remove(0)
            if master in ready:
                try:
                    data = os.read(master, 8192)
                except OSError:
                    sources.remove(master)
                else:
                    os.write(1, data)
    finally:
        os.close(master)
        os.close(app)
        if interactive:
            termios.tcsetattr(0, termios.TCSADRAIN, settings)


def terminate(signum, frame):
    raise SystemExit(128 + signum)


def main():
    signal.signal(signal.SIGTERM, terminate)
    signal.signal(signal.SIGHUP, terminate)
    parser = argparse.ArgumentParser(
        usage="preview [--protocol {http,tcp,ws}] [--remote-port PORT] PORT -- COMMAND [ARG ...]"
    )
    parser.add_argument("--protocol", choices=("http", "tcp", "ws"),
                        help="URL scheme for the printed address and PREVIEW_URL (default: http for TCP tunnels)")
    parser.add_argument("--remote-port", type=int,
                        help="request a specific TCP port on the relay instead of using the profile")
    parser.add_argument("port", type=int)
    arguments = sys.argv[1:]
    separator = arguments.index("--") if "--" in arguments else len(arguments)
    args = parser.parse_args(arguments[:separator])
    command = arguments[separator + 1:]
    if not 1 <= args.port <= 65535 or not command:
        parser.error("expected a port from 1 to 65535 and -- COMMAND")
    remote = args.remote_port
    if remote is None:
        remote = int((PROFILE / "preview-port").read_text())
    elif not 1 <= remote <= 65535 or remote in (80, 443):
        parser.error("--remote-port requires a TCP port from 1 to 65535 other than 80 or 443")
    forward = f"{remote}:127.0.0.1:{args.port}"
    ssh = ["ssh", "-F", str(PROFILE / "preview.conf"), "-T", "-R", forward,
           "preview", "log-format=json"]
    tunnel, master = start_tunnel(ssh)
    try:
        url = endpoint(tunnel, args.protocol)
        if args.remote_port is not None and not url.endswith(f":{remote}"):
            raise RuntimeError(f"relay did not assign the requested port {remote}")
        print(f"Preview: {url}", file=sys.stderr, flush=True)
        return run_app(command, url, tunnel)
    finally:
        stop_tunnel(tunnel, master)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"preview: {error}")
