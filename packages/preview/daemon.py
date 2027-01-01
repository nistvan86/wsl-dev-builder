#!/usr/bin/python3
"""Single-user supervisor for local applications and their sish tunnels."""
import argparse
import asyncio
import base64
from collections import deque
from contextlib import suppress
import ctypes
from datetime import datetime, timezone
import fcntl
from functools import partial
import json
import os
from pathlib import Path
import pty
import signal
import socket
import struct
import subprocess
import sys
import termios
from urllib.parse import urlsplit

PROFILE = Path.home() / ".ssh"
PR_SET_PDEATHSIG = 1
MAX_ACTIVE = 32
MAX_ENDED = 16
MAX_CLIENTS = 64
MAX_REQUEST = 2 * 1024 * 1024
MAX_HISTORY = 512 * 1024
MAX_CHUNKS = 2048
CHUNK_SIZE = 8192
ACTIVE = {"starting", "running", "restarting", "stopping"}


def timestamp():
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


class PreviewError(Exception):
    """A message safe to send to the requesting user."""


def port_number(value, minimum=1):
    if type(value) is not int or not minimum <= value <= 65535:
        raise PreviewError("invalid port number")
    return value


def validate_start(request):
    command = request.get("command")
    if not isinstance(command, list) or not command or not all(
        isinstance(arg, str) and "\0" not in arg for arg in command
    ) or not command[0]:
        raise PreviewError("expected PORT -- COMMAND [ARG ...]")
    cwd = request.get("cwd")
    if not isinstance(cwd, str) or not os.path.isabs(cwd) or "\0" in cwd:
        raise PreviewError("expected an absolute working directory")
    env = request.get("env")
    if not isinstance(env, dict) or not all(
        name and "=" not in name and "\0" not in name and isinstance(value, str) and "\0" not in value
        for name, value in env.items()
    ):
        raise PreviewError("invalid application environment")
    if request.get("protocol") not in (None, "http", "ws", "tcp"):
        raise PreviewError("invalid protocol")
    if request.get("remote_port") is not None and port_number(request["remote_port"]) in (80, 443):
        raise PreviewError("remote TCP port cannot be 80 or 443")


def ssh_command(port, remote):
    if remote is None:
        try:
            remote = port_number(int((PROFILE / "preview-port").read_text()), minimum=0)
        except (OSError, ValueError):
            raise PreviewError("missing or invalid preview profile; run preview-setup") from None
    return ["ssh", "-F", str(PROFILE / "preview.conf"), "-T", "-R",
            f"{remote}:127.0.0.1:{port}", "preview", "log-format=json"]


def assigned_url(line, request):
    try:
        event = json.loads(line)
    except (ValueError, RecursionError):
        return None
    if not isinstance(event, dict) or event.get("msg") != "forwarding started":
        return None
    protocol = request.get("protocol")
    if event.get("url"):
        url = event["url"]
        if protocol:
            url = protocol + "://" + url.partition("://")[2]
    elif event.get("forwardingType") == "TCP" and event.get("addr"):
        url = (protocol or "http") + "://" + event["addr"]
    else:
        return None
    parsed = urlsplit(url)
    if not parsed.hostname or parsed.username or any(c.isspace() for c in url):
        raise PreviewError("invalid endpoint from relay")
    remote = request.get("remote_port")
    if remote is not None and parsed.port != remote:
        raise PreviewError(f"relay did not assign the requested port {remote}")
    return url


def service_cgroup(control=False):
    # systemd delegates one subtree. Each preview gets a directory, never
    # another unit. The manager stays outside all preview kill boundaries.
    relative = Path("/proc/self/cgroup").read_text().strip().split("::")[-1]
    current = Path("/sys/fs/cgroup") / relative.lstrip("/")
    root = current.parent if current.name in ("manager", ".control") else current
    if root.name != "preview.service" or not (root / "cgroup.kill").exists():
        raise PreviewError("expected the preview.service cgroup")
    if not control and current.name != "manager":
        raise PreviewError("preview.service needs cgroup v2 and DelegateSubgroup=manager")
    return root


async def remove_group(group):
    # cgroup.kill includes new sessions, double forks and nested cgroups.
    # On a crash systemd may have removed the directory already.
    if not group or not group.exists():
        return
    with suppress(FileNotFoundError):
        if "populated 1" in (group / "cgroup.events").read_text():
            (group / "cgroup.kill").write_text("1")
        for _ in range(50):
            if "populated 0" in (group / "cgroup.events").read_text():
                for directory in sorted(group.rglob("*/"), reverse=True):
                    if directory.is_dir():
                        directory.rmdir()
                group.rmdir()
                return
            await asyncio.sleep(.04)
        raise PreviewError("preview cgroup still populated after forced shutdown")


async def clear_groups(root):
    await asyncio.gather(*(remove_group(group) for group in root.glob("port-[0-9]*")))


def spawn(argv, group, **options):
    """Enter the right cgroup before exec, including any subsequently forked children."""
    parent = os.getpid()
    libc = ctypes.CDLL(None)
    master, slave = pty.openpty()

    def prepare_child():
        # No worker threads in this daemon. A controlling terminal provides
        # hangup on parent death even where AppArmor denies direct signals.
        if libc.prctl(PR_SET_PDEATHSIG, signal.SIGKILL, 0, 0, 0) != 0:
            raise RuntimeError("could not arm parent-death signal")
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
        os.close(slave)
        if group:
            (group / "cgroup.procs").write_text("0")
        if os.getppid() != parent:
            os._exit(126)

    try:
        child = subprocess.Popen(
            argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0,
            start_new_session=True, pass_fds=(slave,), preexec_fn=prepare_child, **options
        )
    except BaseException:
        os.close(master)
        raise
    finally:
        os.close(slave)
    return child, master


class History:
    def __init__(self):
        self.chunks = deque()
        self.size = 0
        self.observers = set()

    def add(self, stream, data):
        chunk = (timestamp(), stream, data)
        self.chunks.append(chunk)
        self.size += len(data)
        while self.size > MAX_HISTORY or len(self.chunks) > MAX_CHUNKS:
            self.size -= len(self.chunks.popleft()[2])
        for queue in tuple(self.observers):
            if queue.full():
                self.observers.remove(queue)
                # A lagging client must never stall pipe reads or other clients.
                while not queue.empty():
                    queue.get_nowait()
                queue.put_nowait(PreviewError("output overrun; reattach or read preview logs"))
            else:
                queue.put_nowait(chunk)

    def tail(self, lines):
        if not lines:
            return []
        result = []
        # Count newline boundaries across reads, including partial last lines.
        remaining = lines
        if self.chunks and self.chunks[-1][2].endswith(b"\n"):
            remaining += 1
        for time, stream, data in reversed(self.chunks):
            count = data.count(b"\n")
            if count >= remaining:
                suffix = data.rsplit(b"\n", remaining)
                data = b"\n".join(suffix[1:])
                if data:
                    result.append((time, stream, data))
                break
            result.append((time, stream, data))
            remaining -= count
        return reversed(result)


class Preview:
    def __init__(self, request, root):
        self.request = request
        self.port = request["port"]
        self.group = root / f"port-{self.port}" if root else None
        self.history = History()
        self.state = "starting"
        self.started_at = timestamp()
        self.url = self.reason = self.code = None
        self.app = self.tunnel = None
        self.app_group = self.group / "app" if self.group else None
        self.restart_result = None
        self.masters = {}
        self.pipes = {}
        self.pending = b""
        self.ssh_error = ""
        self.attached = 0
        self.ready = asyncio.Event()
        self.stop = asyncio.Event()
        self.cleanup_failed = False
        self.done = asyncio.Event()
        self.changed = asyncio.Event()

    def status(self):
        return dict(port=self.port, state=self.state, url=self.url,
                    command=os.path.basename(self.request["command"][0])[:128],
                    cwd=self.request["cwd"], started_at=self.started_at,
                    app_pid=self.app.pid if self.app else None,
                    tunnel_pid=self.tunnel.pid if self.tunnel else None,
                    attached=self.attached, exit_code=self.code if self.done.is_set() else None,
                    reason=self.reason)

    def watch(self, process, master, stdout, stderr):
        self.masters[process] = master
        loop = asyncio.get_running_loop()
        for pipe, stream in ((process.stdout, stdout), (process.stderr, stderr)):
            os.set_blocking(pipe.fileno(), False)
            self.pipes[pipe] = stream
            loop.add_reader(pipe, self.read, pipe)
        # Separate pid notifications from EOF: descendants can inherit pipes.
        pidfd = os.pidfd_open(process.pid)

        def exited():
            loop.remove_reader(pidfd)
            os.close(pidfd)
            self.changed.set()
        loop.add_reader(pidfd, exited)

    def read(self, pipe):
        stream = self.pipes[pipe]
        try:
            data = pipe.read(CHUNK_SIZE)
        except OSError:
            data = b""
        if data is None:
            return
        if not data:
            asyncio.get_running_loop().remove_reader(pipe)
            del self.pipes[pipe]
            pipe.close()
            self.changed.set()
            return
        self.history.add(stream, data)
        if stream == "ssh-stderr":
            self.ssh_error = data.decode(errors="replace").strip()[-512:]
        if stream == "ssh" and self.state == "starting":
            self.pending += data
            self.changed.set()

    def request_stop(self):
        if self.state in ACTIVE:
            self.state = "stopping"
            self.stop.set()
            self.changed.set()

    async def handshake(self):
        while not self.stop.is_set():
            while b"\n" in self.pending:
                line, self.pending = self.pending.split(b"\n", 1)
                url = assigned_url(line, self.request)
                if url:
                    return url
            if len(self.pending) > 65536:
                raise PreviewError("invalid SSH announcement")
            if self.tunnel.poll() is not None or self.tunnel.stdout.closed:
                raise PreviewError("SSH exited before announcing a tunnel")
            self.changed.clear()
            await self.changed.wait()

    def check_port(self):
        with socket.socket() as check:
            check.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                check.bind(("127.0.0.1", self.port))
            except OSError as error:
                raise PreviewError(f"cannot use local port {self.port}: {error.strerror}") from None

    def launch_app(self, url):
        if self.app_group:
            self.app_group.mkdir()
        env = dict(self.request["env"], PREVIEW_URL=url)
        try:
            self.app, master = spawn(self.request["command"], self.app_group, stdin=subprocess.DEVNULL,
                                     cwd=self.request["cwd"], env=env)
        except OSError as error:
            if error.filename == self.request["cwd"]:
                self.reason = f"cannot enter application working directory: {error.strerror}"
            else:
                executable = os.path.basename(self.request["command"][0])[:128]
                self.reason = f"cannot execute {executable!r}: {error.strerror}"
            self.code = 127 if isinstance(error, FileNotFoundError) else 1
            return False
        self.watch(self.app, master, "stdout", "stderr")
        return True

    async def restart_app(self):
        # Reserve synchronously. Only the supervisor ever replaces children,
        # even when the requesting client disconnects mid-operation.
        if self.state != "running" or self.app.poll() is not None:
            raise PreviewError(f"preview {self.port} has no running app available for restart ({self.state})")
        self.state = "restarting"
        self.restart_result = asyncio.get_running_loop().create_future()
        self.changed.set()
        if not await asyncio.shield(self.restart_result):
            raise PreviewError(f"application restart failed: {self.reason}")

    def check_tunnel(self):
        if self.tunnel.poll() is not None or self.tunnel.stdout.closed:
            raise PreviewError("SSH tunnel disconnected")

    async def replace_app(self):
        self.history.add("preview", b"restarting application\n")
        await self.cleanup(app_only=True)
        self.finish_pipes((self.app.stdout, self.app.stderr))
        self.app = None
        if self.stop.is_set():
            return False
        self.check_tunnel()
        self.check_port()
        if not self.launch_app(self.url):
            return False
        # Catch immediate failures (e.g. configuration or bind errors) without
        # assuming that a launched application is ready to serve requests.
        await asyncio.sleep(.25)
        if self.stop.is_set():
            return False
        self.check_tunnel()
        if self.app.poll() is not None:
            raise PreviewError(f"replacement exited during startup with status {self.app.returncode}")
        self.state = "running"
        self.history.add("preview", b"application restarted\n")
        self.restart_result.set_result(True)
        self.restart_result = None
        return True

    async def supervise(self):
        self.check_port()
        if self.group:
            await remove_group(self.group)
            self.group.mkdir()
        ssh = ssh_command(self.port, self.request.get("remote_port"))
        self.tunnel, master = spawn(ssh, self.group, stdin=subprocess.PIPE)
        self.watch(self.tunnel, master, "ssh", "ssh-stderr")
        async with asyncio.timeout(10):
            url = await self.handshake()
        if self.stop.is_set():
            return
        if self.tunnel.poll() is not None:
            raise PreviewError("SSH exited during startup")
        if not self.launch_app(url):
            return
        self.url = url
        self.pending = b""
        self.state = "running"
        self.ready.set()
        while not self.stop.is_set():
            status = self.app.poll()
            if status is not None:
                self.code = status if status >= 0 else 128 - status
                self.reason = f"application exited with status {self.code}"
                return
            self.check_tunnel()
            if self.restart_result is not None:
                if not await self.replace_app():
                    return
                continue
            self.changed.clear()
            await self.changed.wait()

    def close_master(self, process):
        master = self.masters.pop(process, None)
        if master is not None:
            with suppress(OSError):
                os.close(master)

    def finish_pipes(self, pipes):
        for pipe in pipes:
            if pipe not in self.pipes:
                continue
            # Drain the final pipe buffer even when pidfd fires before EOF.
            for _ in range(128):
                if pipe.closed:
                    break
                self.read(pipe)
            if not pipe.closed:
                asyncio.get_running_loop().remove_reader(pipe)
                pipe.close()
                self.pipes.pop(pipe, None)

    async def wait_empty(self, processes, group, seconds):
        deadline = asyncio.get_running_loop().time() + seconds
        while True:
            alive = any(p.poll() is None for p in processes)
            populated = group and group.exists() and "populated 1" in (
                group / "cgroup.events").read_text()
            if not alive and not populated:
                return True
            if asyncio.get_running_loop().time() >= deadline:
                return False
            await asyncio.sleep(.04)

    async def cleanup(self, app_only=False):
        group = self.app_group if app_only else self.group
        targets = (self.app,) if app_only else (self.app, self.tunnel)
        processes = [p for p in targets if p is not None]

        def signal_tree(process, sig):
            if process.poll() is None or not group:
                with suppress(ProcessLookupError, PermissionError):
                    os.killpg(process.pid, sig)

        if not app_only and self.tunnel:
            with suppress(OSError):
                self.tunnel.stdin.write(b"\x03")
            with suppress(OSError):
                self.tunnel.stdin.close()
        if self.app:
            signal_tree(self.app, signal.SIGTERM)
        if not await self.wait_empty(processes, group, 1.5):
            for process in processes:
                signal_tree(process, signal.SIGTERM)
                self.close_master(process)
            if not await self.wait_empty(processes, group, 1):
                for process in processes:
                    signal_tree(process, signal.SIGKILL)
                await remove_group(group)
                if not await self.wait_empty(processes, group, 2):
                    raise PreviewError("processes still present after forced shutdown")
        for process in processes:
            self.close_master(process)
        await remove_group(group)

    async def run(self, previous):
        self.code = 0
        try:
            if previous:
                await previous.done.wait()
                if previous.cleanup_failed:
                    raise PreviewError("previous preview could not be cleaned up")
                previous = None
            if not self.stop.is_set():
                await self.supervise()
        except TimeoutError:
            self.code, self.reason = 1, "timed out waiting for sish"
        except PreviewError as error:
            self.code, self.reason = 1, str(error)
        except OSError as error:
            self.code = 127 if isinstance(error, FileNotFoundError) else 1
            self.reason = f"could not launch preview: {error.strerror}"
        except Exception as error:
            self.code, self.reason = 1, f"startup or supervision failed ({type(error).__name__})"
        finally:
            self.state = "stopping"
            try:
                await self.cleanup()
            except Exception as error:
                self.cleanup_failed = True
                self.reason = f"cleanup failed ({type(error).__name__})"
                self.code = self.code or 1
            for process in list(self.masters):
                self.close_master(process)
            self.finish_pipes(list(self.pipes))
            if not self.reason:
                self.reason = "stopped by request"
            self.state = "failed" if self.code else "stopped"
            self.history.add("preview", (self.reason + "\n").encode())
            self.ready.set()
            self.done.set()
            if self.restart_result is not None:
                self.restart_result.set_result(False)
            for queue in self.history.observers:
                if not queue.full():
                    queue.put_nowait(None)
            print(f"preview {self.port} {self.state}: {self.reason}", file=sys.stderr, flush=True)


async def send(writer, kind, **fields):
    writer.write(json.dumps(dict(type=kind, **fields)).encode() + b"\n")
    try:
        await asyncio.wait_for(writer.drain(), 5)
    except TimeoutError:
        writer.transport.abort()
        raise


async def watch_client(reader, preview, attached):
    while True:
        line = await reader.readline()
        if not line:
            return
        if attached and json.loads(line) == {"op": "interrupt"}:
            preview.request_stop()


async def output(writer, chunk, logs):
    time, stream, data = chunk
    if not logs and stream not in ("stdout", "stderr"):
        return
    await send(writer, "output", stream=stream, time=time,
               data=base64.b64encode(data).decode("ascii"))


async def observe(writer, preview, request, attached):
    logs = request["op"] == "logs"
    queue = asyncio.Queue(maxsize=128)
    follow = (attached or request.get("follow")) and not preview.done.is_set()
    # Subscribe before waiting for readiness. Only later attachments and logs
    # need a replay, taken in the same event-loop turn as the subscription.
    recent = [] if request["op"] == "start" else preview.history.tail(request.get("tail", 100))
    if follow:
        preview.history.observers.add(queue)
    try:
        if not logs:
            await preview.ready.wait()
            if not preview.url:
                message = preview.reason
                if preview.ssh_error:
                    message += f": {preview.ssh_error}"
                await send(writer, "error", message=message, code=preview.code or 1)
                return
            await send(writer, "ready", url=preview.url)
            if not attached:
                await send(writer, "exit", code=0)
                return
        for chunk in recent:
            await output(writer, chunk, logs)
        while follow:
            if preview.done.is_set() and queue.empty():
                break
            chunk = await queue.get()
            if isinstance(chunk, PreviewError):
                raise chunk
            if chunk is None:
                break
            await output(writer, chunk, logs)
        message = None
        if not logs and preview.code:
            message = preview.reason
            if preview.reason.startswith("SSH") and preview.ssh_error:
                message += f": {preview.ssh_error}"
        await send(writer, "exit", code=0 if logs else preview.code, message=message)
    finally:
        preview.history.observers.discard(queue)


class Daemon:
    def __init__(self, root):
        self.root = root
        self.previews = {}
        self.ended = {}
        self.tasks = set()
        self.clients = set()
        self.closing = False
        self.stopped = asyncio.Event()

    def prune(self, preview, task):
        self.tasks.discard(task)
        # A restarted port may already belong to its replacement.
        if self.previews.get(preview.port) is not preview:
            return
        # Completion callbacks run in termination order, even when several
        # previews finish during the same event-loop turn.
        self.ended[preview.port] = None
        if len(self.ended) > MAX_ENDED:
            port = next(iter(self.ended))
            del self.ended[port]
            del self.previews[port]

    def start(self, request, previous=None):
        if self.closing:
            raise PreviewError("daemon shutting down")
        port = request["port"]
        current = self.previews.get(port)
        if current and current.state in ACTIVE and current is not previous:
            raise PreviewError(f"port {port} already has an active preview")
        if len(self.tasks) >= MAX_ACTIVE and not (previous and previous.state == "running"):
            raise PreviewError("too many active previews")
        if previous:
            if previous.state in ("starting", "restarting", "stopping"):
                raise PreviewError(f"preview is {previous.state}")
            previous.request_stop()
        # Reserve synchronously before any await, including during restart.
        preview = Preview(request, self.root)
        self.ended.pop(port, None)
        self.previews.pop(port, None)
        self.previews[port] = preview
        task = asyncio.create_task(preview.run(previous))
        self.tasks.add(task)
        task.add_done_callback(partial(self.prune, preview))
        return preview

    async def dispatch(self, reader, writer, request):
        if not isinstance(request, dict):
            raise PreviewError("expected an object")
        op = request.get("op")
        if op == "shutdown":
            self.stopped.set()
            return
        if op == "list":
            await send(writer, "result", data=[p.status() for p in self.previews.values()])
            return
        if op == "stop" and request.get("all") is True:
            targets = [p for p in self.previews.values() if p.state in ACTIVE]
            for preview in targets:
                preview.request_stop()
            await asyncio.gather(*(p.done.wait() for p in targets))
            if any(item.cleanup_failed for item in targets):
                raise PreviewError("incomplete cleanup; inspect preview list and the service journal")
            await send(writer, "result", data=f"Stopped {len(targets)} preview(s)")
            return

        port = port_number(request.get("port"))
        preview = self.previews.get(port)
        if op == "start":
            validate_start(request)
            preview = self.start(request)
        elif not preview:
            raise PreviewError(f"no preview for port {port}")
        elif op == "status":
            await send(writer, "result", data=preview.status())
            return
        elif op == "stop":
            preview.request_stop()
            await preview.done.wait()
            if preview.cleanup_failed:
                raise PreviewError(preview.reason)
            await send(writer, "result", data=f"Stopped preview {port}")
            return
        elif op == "restart-app":
            await preview.restart_app()
            await send(writer, "ready", url=preview.url)
            await send(writer, "exit", code=0)
            return
        elif op == "restart":
            preview = self.start(preview.request, previous=preview)
        elif op == "attach":
            if preview.state not in ("starting", "running", "restarting"):
                raise PreviewError(f"preview is {preview.state}; inspect preview logs {port}")
        elif op == "logs":
            tail = request.get("tail", 100)
            if type(tail) is not int or tail < 0:
                raise PreviewError("invalid log tail")
        else:
            raise PreviewError("invalid operation")

        attached = op == "attach" or (op == "start" and not request.get("detach"))
        if attached:
            preview.attached += 1
        monitor = asyncio.create_task(watch_client(reader, preview, attached))
        stream = asyncio.create_task(observe(writer, preview, request, attached))
        try:
            done, _ = await asyncio.wait([monitor, stream], return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        finally:
            if attached:
                preview.attached -= 1
            monitor.cancel()
            stream.cancel()
            await asyncio.gather(monitor, stream, return_exceptions=True)

    async def client(self, reader, writer):
        task = asyncio.current_task()
        try:
            peer = writer.get_extra_info("socket").getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12)
            if struct.unpack("3i", peer)[1] != os.getuid() or len(self.clients) >= MAX_CLIENTS:
                return
            self.clients.add(task)
            line = await asyncio.wait_for(reader.readline(), 5)
            if not line or self.closing:
                return
            request = json.loads(line)
            del line
            await self.dispatch(reader, writer, request)
        except (ConnectionError, TimeoutError):
            pass
        except (ValueError, RecursionError, PreviewError) as error:
            message = str(error) if isinstance(error, PreviewError) else "invalid request"
            with suppress(ConnectionError, TimeoutError):
                await send(writer, "error", message=message, code=1)
        finally:
            self.clients.discard(task)
            writer.close()

    async def shutdown(self):
        self.closing = True
        for preview in self.previews.values():
            preview.request_stop()
        await asyncio.gather(*self.tasks)
        if self.clients:
            _, pending = await asyncio.wait(self.clients, timeout=.5)
            for task in pending:
                task.cancel()


def runtime_directory():
    return Path(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}") / "preview"


async def stop_service():
    # Some Incus profiles deny signals even between same-user processes.
    # Ask the event loop to exit and wait for its directory lock to release.
    runtime = runtime_directory()
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as peer:
        peer.settimeout(1)
        with suppress(OSError):
            peer.connect(str(runtime / "daemon.sock"))
            peer.sendall(b'{"op":"shutdown"}\n')
    with_lock = os.open(runtime, os.O_DIRECTORY)
    try:
        for _ in range(120):
            try:
                fcntl.flock(with_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return
            except BlockingIOError:
                await asyncio.sleep(.05)
    finally:
        os.close(with_lock)


async def main(managed):
    runtime = runtime_directory()
    runtime.mkdir(mode=0o700, exist_ok=True)
    if runtime.is_symlink() or runtime.stat().st_uid != os.getuid() or runtime.stat().st_mode & 0o077:
        raise PreviewError("preview runtime directory must be private and owned by this user")
    # Keep one daemon per runtime directory. A stale socket after SIGKILL is safe
    # to remove only after acquiring exclusive ownership.
    lock = os.open(runtime, os.O_DIRECTORY)
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    path = runtime / "daemon.sock"
    if path.is_socket():
        path.unlink()
    root = service_cgroup() if managed else None
    if root:
        await clear_groups(root)
    daemon = Daemon(root)
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        loop.add_signal_handler(sig, daemon.stopped.set)
    server = await asyncio.start_unix_server(daemon.client, path=path, limit=MAX_REQUEST)
    path.chmod(0o600)
    if managed:
        address = os.environ["NOTIFY_SOCKET"]
        if address.startswith("@"):
            address = "\0" + address[1:]
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as notify:
            notify.sendto(b"READY=1", address)
    try:
        async with server:
            await daemon.stopped.wait()
    finally:
        path.unlink(missing_ok=True)
        await daemon.shutdown()
        os.close(lock)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--managed", action="store_true", help="run under preview.service")
    parser.add_argument("--shutdown", action="store_true", help="stop a running daemon")
    parser.add_argument("--cleanup", action="store_true", help="clear remaining service cgroups")
    args = parser.parse_args()
    try:
        if args.shutdown:
            asyncio.run(stop_service())
        elif args.cleanup:
            root = service_cgroup(control=True)
            manager = root / "manager"
            if manager.exists() and str(os.getpid()) not in (manager / "cgroup.procs").read_text().split():
                (manager / "cgroup.kill").write_text("1")
            asyncio.run(clear_groups(root))
        else:
            asyncio.run(main(args.managed))
    except (OSError, PreviewError) as error:
        sys.exit(f"preview daemon: {error}")
