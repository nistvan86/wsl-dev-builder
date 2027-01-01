#!/usr/bin/python3
"""Client for the per-user preview daemon."""
import argparse
import base64
import json
import os
import select
import signal
import socket
import struct
import sys
import termios
import tty
from contextlib import contextmanager


def port_number(value):
    try:
        port = int(value)
    except ValueError:
        raise argparse.ArgumentTypeError("expected a port number") from None
    if not 1 <= port <= 65535:
        raise argparse.ArgumentTypeError("port must be between 1 and 65535")
    return port


def remote_port(value):
    port = port_number(value)
    if port in (80, 443):
        raise argparse.ArgumentTypeError("remote TCP port cannot be 80 or 443")
    return port


def nonnegative(value):
    number = int(value)
    if number < 0:
        raise argparse.ArgumentTypeError("must be nonnegative")
    return number


def request_from_args(arguments):
    operations = ("list", "status", "attach", "logs", "stop", "restart", "restart-app")
    if arguments and arguments[0] in operations:
        op = arguments[0]
        parser = argparse.ArgumentParser(prog=f"preview {op}")
        if op in ("list", "status"):
            parser.add_argument("--json", action="store_true")
        if op == "stop":
            group = parser.add_mutually_exclusive_group(required=True)
            group.add_argument("port", type=port_number, nargs="?")
            group.add_argument("--all", action="store_true")
        elif op != "list":
            parser.add_argument("port", type=port_number)
        if op == "logs":
            parser.add_argument("--tail", type=nonnegative, default=100)
            parser.add_argument("--follow", action="store_true")
        args = parser.parse_args(arguments[1:])
        request = {"op": op}
        if getattr(args, "port", None) is not None:
            request["port"] = args.port
        if getattr(args, "all", False):
            request["all"] = True
        if op == "logs":
            request.update(tail=args.tail, follow=args.follow)
        return request, getattr(args, "json", False)

    parser = argparse.ArgumentParser(
        prog="preview",
        usage="preview [--detach] [--protocol {http,tcp,ws}] [--remote-port PORT] PORT -- COMMAND [ARG ...]",
        epilog="Management commands: list, status, attach, logs, stop, restart, restart-app",
    )
    parser.add_argument("-d", "--detach", action="store_true")
    parser.add_argument("--protocol", choices=("http", "tcp", "ws"))
    parser.add_argument("--remote-port", type=remote_port)
    parser.add_argument("port", type=port_number)
    separator = arguments.index("--") if "--" in arguments else len(arguments)
    args = parser.parse_args(arguments[:separator])
    command = arguments[separator + 1:]
    if not command:
        parser.error("expected -- COMMAND after the local port")
    return {
        "op": "start", "port": args.port, "detach": args.detach,
        "protocol": args.protocol, "remote_port": args.remote_port,
        "command": command, "cwd": os.getcwd(), "env": dict(os.environ),
    }, False


def send_message(sock, message):
    sock.sendall(json.dumps(message, ensure_ascii=True).encode() + b"\n")


def connect():
    runtime = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    path = os.path.join(runtime, "preview", "daemon.sock")
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        sock.connect(path)
        credentials = sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
        _, uid, _ = struct.unpack("3i", credentials)
        if uid != os.getuid():
            raise PermissionError("daemon peer is owned by a different user")
    except OSError as error:
        sock.close()
        raise RuntimeError(
            f"cannot connect to preview daemon at {path}: {error}. "
            "Check systemctl --user status preview.service and journalctl --user -u preview.service; "
            "run preview-setup or systemctl --user start preview.service."
        ) from error
    return sock


@contextmanager
def detach_keys(enabled):
    # Keep ISIG enabled so Ctrl+C is delivered as SIGINT.
    settings = None
    if enabled and os.isatty(0):
        settings = termios.tcgetattr(0)
        tty.setcbreak(0, termios.TCSANOW)
    try:
        yield settings is not None
    finally:
        if settings is not None:
            termios.tcsetattr(0, termios.TCSANOW, settings)


def print_result(op, data, as_json):
    if as_json:
        print(json.dumps(data, indent=2))
    elif op == "list":
        for item in data:
            print(f"{item.get('port')}  {item.get('state')}  {item.get('url') or '-'}  "
                  f"{item.get('command') or '-'}  {item.get('cwd') or '-'}  {item.get('started_at') or '-'}")
    elif op == "status":
        for key in ("port", "url", "state", "command", "cwd", "started_at", "app_pid",
                    "tunnel_pid", "attached", "exit_code", "reason"):
            print(f"{key}: {data.get(key) if data.get(key) is not None else '-'}")
    else:
        print(data)


def output_event(event, logs):
    data = base64.b64decode(event["data"], validate=True)
    stream = event.get("stream")
    if logs:
        # Keep each captured chunk intact, including partial lines.
        prefix = f"{event.get('time', '-')} {stream}: ".encode()
        sys.stdout.buffer.write(prefix + data)
        if not data.endswith(b"\n"):
            sys.stdout.buffer.write(b"\n")
        sys.stdout.buffer.flush()
    else:
        target = sys.stdout if stream == "stdout" else sys.stderr
        target.buffer.write(data)
        target.buffer.flush()


def run(request, as_json):
    op = request["op"]
    attached = op == "attach" or (op == "start" and not request["detach"])
    interrupt = False
    quitting = False

    def on_interrupt(signum, frame):
        nonlocal interrupt, quitting
        if attached:
            interrupt = True
        else:
            quitting = True

    def on_disconnect(signum, frame):
        nonlocal quitting
        quitting = True

    old_handlers = {}
    for sig, handler in ((signal.SIGINT, on_interrupt), (signal.SIGTERM, on_disconnect),
                         (signal.SIGHUP, on_disconnect)):
        old_handlers[sig] = signal.signal(sig, handler)
    try:
        with connect() as sock, detach_keys(attached) as keyboard:
            send_message(sock, request)
            pending = b""
            while not quitting:
                if interrupt:
                    send_message(sock, {"op": "interrupt"})
                    interrupt = False
                # A timeout lets signal handlers take effect even if select is restarted.
                readers = [sock, 0] if keyboard else [sock]
                ready, _, _ = select.select(readers, [], [], 0.2)
                if keyboard and 0 in ready:
                    keys = os.read(0, 4096)
                    if b"\x1d" in keys or not keys:
                        return 0
                if sock not in ready:
                    continue
                chunk = sock.recv(65536)
                if not chunk:
                    raise RuntimeError("daemon disconnected before completing the request")
                pending += chunk
                if len(pending) > 16 * 1024 * 1024:
                    raise RuntimeError("daemon response exceeds size limit")
                while b"\n" in pending:
                    line, pending = pending.split(b"\n", 1)
                    event = json.loads(line)
                    kind = event.get("type")
                    if kind == "ready":
                        print(f"Preview: {event['url']}", file=sys.stderr, flush=True)
                    elif kind == "output":
                        output_event(event, op == "logs")
                    elif kind == "result":
                        print_result(op, event.get("data"), as_json)
                        return 0
                    elif kind == "error":
                        print(f"preview: {event.get('message', 'daemon error')}", file=sys.stderr)
                        return int(event.get("code") or 1)
                    elif kind == "exit":
                        if event.get("message"):
                            print(f"preview: {event['message']}", file=sys.stderr)
                        return int(event.get("code", 0))
                    else:
                        raise RuntimeError("unknown daemon response")
            return 0
    finally:
        for sig, handler in old_handlers.items():
            signal.signal(sig, handler)


def main():
    request, as_json = request_from_args(sys.argv[1:])
    try:
        return run(request, as_json)
    except (OSError, ValueError, RuntimeError) as error:
        print(f"preview: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
