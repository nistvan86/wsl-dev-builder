"""Offline integration tests for the real preview daemon and CLI on Linux."""
import json
import os
from pathlib import Path
import pty
import select
import signal
import socket
import stat
import subprocess
import tempfile
import time
import unittest

PACKAGE = Path(__file__).resolve().parents[1] / "packages" / "preview"
PYTHON = "/usr/bin/python3"
CLI = [PYTHON, PACKAGE / "preview.py"]
TIMEOUT = 10

# Use files in the daemon's private test HOME to control each fake relay.
# Both the assigned address and SSH arguments are observable across restarts.
SSH = r"""#!/usr/bin/python3
import json
import os
from pathlib import Path
import signal
import sys
import time

root = Path.home()
forward = sys.argv[sys.argv.index("-R") + 1]
remote, host, port = forward.split(":")
assert host == "127.0.0.1"
assert sys.argv[sys.argv.index("-F") + 1] == str(root / ".ssh/preview.conf")
assert sys.argv[-2:] == ["preview", "log-format=json"]
assert "CLIENT_ONLY" not in os.environ
requests = root / ("ssh-" + port)
with requests.open("a") as out:
    print(json.dumps([os.getpid(), forward]), file=out)
mode = (root / ("mode-" + port)).read_text()
if mode == "fail":
    sys.exit("relay refused forwarding")
if mode == "hold":
    while not (root / ("release-" + port)).exists():
        time.sleep(0.01)
if mode == "stuck":
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
assigned = int(remote) or 20000 + len(requests.read_text().splitlines())
if mode == "different":
    assigned += 1
print(json.dumps({"msg": "forwarding started", "forwardingType": "TCP",
                  "addr": f"127.0.0.1:{assigned}"}), flush=True)
if mode == "flood":
    while not (root / ("go-" + port)).exists():
        time.sleep(0.01)
    print("x" * 2000000, file=sys.stderr, flush=True)
    print("y" * 2000000, flush=True)
    (root / ("drained-" + port)).touch()
data = sys.stdin.buffer.read()
(root / ("shutdown-" + port)).write_bytes(data)
if mode == "stuck":
    time.sleep(30)
"""

APP = r"""#!/usr/bin/python3
import json
import os
from pathlib import Path
import subprocess
import sys
import time

port, *args = sys.argv[1:]
if Path("fail-" + port).exists():
    sys.exit(9)
if args == ["hold"]:
    import signal
    def shutdown(*_):
        Path("term-" + port).touch()
        while not Path("release-" + port).exists():
            time.sleep(.01)
        sys.exit(0)
    signal.signal(signal.SIGTERM, shutdown)
if args and args[0] == "listen":
    import socket
    listener = socket.socket()
    listener.bind(("127.0.0.1", int(port)))
    listener.listen()
print(json.dumps([os.getcwd(), args, os.environ["CLIENT_ONLY"], os.environ["PREVIEW_URL"]]),
      flush=True)
print("app stderr", file=sys.stderr, flush=True)
if args == ["exit"]:
    sys.exit(7)
if args == ["child"]:
    child = subprocess.Popen(["sleep", "60"])
    Path("child-" + port).write_text(str(child.pid))
if args == ["flood"]:
    while not (Path.home() / ("drained-" + port)).exists():
        time.sleep(0.01)
    for i in range(16000):
        print(f"{i:05d} " + "x" * 1024)
    print("flood complete", flush=True)
event = Path("event-" + port)
while True:
    if event.exists():
        print(event.read_text(), flush=True)
        event.unlink()
    time.sleep(0.01)
"""


def until(condition):
    deadline = time.monotonic() + TIMEOUT
    while time.monotonic() < deadline:
        value = condition()
        if value:
            return value
        time.sleep(0.02)
    raise AssertionError(f"Timed out waiting for {condition}")


def read_until(fd, marker):
    if not isinstance(fd, int):
        fd = fd.fileno()
    data = b""
    deadline = time.monotonic() + TIMEOUT
    while marker not in data:
        if not select.select([fd], [], [], max(0, deadline - time.monotonic()))[0]:
            raise AssertionError(f"Missing {marker!r} in {data[-500:]!r}")
        chunk = os.read(fd, 8192)
        if not chunk:
            raise AssertionError(f"Unexpected EOF waiting for {marker!r}: {data[-500:]!r}")
        data += chunk
    return data


class Preview(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory(dir="/tmp")
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name)
        cls.cwd = cls.root / "project with spaces"
        cls.cwd.mkdir()
        cls.used_ports = set()
        profile = cls.root / ".ssh"
        profile.mkdir(mode=0o700)
        (profile / "preview.conf").write_text("Host preview\n")
        (profile / "preview-port").write_text("0\n")
        for path, source in [(cls.root / "ssh", SSH), (cls.cwd / "example", APP)]:
            path.write_text(source)
            path.chmod(0o700)
        cls.env = dict(HOME=str(cls.root), XDG_RUNTIME_DIR=str(cls.root),
                       PATH=f"{cls.root}:/usr/bin:/bin")
        cls.client_env = dict(cls.env, PATH=f"{cls.cwd}:/usr/bin:/bin", CLIENT_ONLY="client",
                              PREVIEW_URL="stale")
        cls.sock = cls.root / "preview/daemon.sock"
        cls.daemon = subprocess.Popen([PYTHON, PACKAGE / "daemon.py"], cwd=cls.root,
                                      env=cls.env, stdin=subprocess.DEVNULL)
        cls.addClassCleanup(cls.shutdown)
        until(lambda: cls.sock.is_socket() or cls.daemon.poll() is not None)
        assert cls.daemon.poll() is None

    @classmethod
    def shutdown(cls):
        if cls.daemon.poll() is None:
            cls.daemon.terminate()
            try:
                cls.daemon.wait(timeout=TIMEOUT)
            except subprocess.TimeoutExpired:
                cls.daemon.kill()
                cls.daemon.wait()
                raise
        assert cls.daemon.returncode == 0

    def tearDown(self):
        if self.daemon.poll() is None:
            self.cli("stop", "--all")

    def cli(self, *args, failure=False, management=False):
        cwd = self.root if management else self.cwd
        env = self.env if management else self.client_env
        result = subprocess.run([*CLI, *map(str, args)], cwd=cwd, env=env,
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=TIMEOUT)
        self.assertEqual(result.returncode != 0, failure, result)
        return result

    def client(self, *args):
        process = subprocess.Popen([*CLI, *map(str, args)], cwd=self.cwd, env=self.client_env,
                                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, start_new_session=True)

        def cleanup():
            process.kill()
            process.communicate(timeout=TIMEOUT)

        self.addCleanup(cleanup)
        return process

    def command(self, port, *args, mode="normal"):
        (self.root / f"mode-{port}").write_text(mode)
        return [port, "--", "example", port, *args]

    def status(self, port):
        return json.loads(self.cli("status", port, "--json").stdout)

    def running(self, port, attached=0):
        def ready():
            info = self.status(port)
            if info["state"] == "running" and info["attached"] == attached:
                return info
        return until(ready)

    def requests(self, port):
        return [json.loads(line) for line in (self.root / f"ssh-{port}").read_text().splitlines()]

    def gone(self, *pids):
        for pid in pids:
            until(lambda: not Path(f"/proc/{pid}").exists())

    def port(self):
        # Keep test cases independent of host services and of retained history
        # from other cases in the same daemon.
        while True:
            with socket.socket() as sock:
                sock.bind(("127.0.0.1", 0))
                port = sock.getsockname()[1]
            if port not in self.used_ports:
                self.used_ports.add(port)
                return port

    def test_foreground(self):
        port = self.port()
        result = self.cli(*self.command(port, "exit"), failure=True)
        self.assertEqual(result.returncode, 7)
        url = "http://127.0.0.1:20001"
        self.assertIn(f"Preview: {url}\n".encode(), result.stderr)
        self.assertIn(b"app stderr", result.stderr)
        self.assertEqual(json.loads(result.stdout), [str(self.cwd), ["exit"], "client", url])
        info = self.status(port)
        self.assertEqual((info["state"], info["exit_code"]), ("failed", 7))
        self.assertEqual((self.root / f"shutdown-{port}").read_bytes(), b"\x03")
        self.gone(self.requests(port)[0][0])
        logs = self.cli("logs", port).stdout
        self.assertIn(b"stderr: app stderr", logs)
        self.assertIn(b"stdout: ", logs)

    def test_foreground_startup_output(self):
        port = self.port()
        self.command(port)
        # A foreground start must deliver all initial output, even when the
        # application writes more lines than the default attachment replay.
        result = self.cli(port, "--", PYTHON, "-c",
                          'import os; os.write(1, "".join(f"{n}\\n" for n in range(500)).encode())')
        self.assertEqual(result.stdout.splitlines(), [str(n).encode() for n in range(500)])

    def test_detach_and_restart(self):
        first = self.port()
        second = self.port()
        for port, option in [(first, "-d"), (second, "--detach")]:
            result = self.cli(option, *self.command(port, "a b", "$HOME; *", ""))
            info = self.running(port)
            self.assertIn(f"Preview: {info['url']}\n".encode(), result.stderr)
            self.assertEqual(info["cwd"], str(self.cwd))
            self.assertIn("example", info["command"])
            self.assertTrue(info["started_at"])
        listing = json.loads(self.cli("list", "--json").stdout)
        self.assertEqual({i["port"] for i in listing if i["state"] == "running"}, {first, second})
        self.assertIn(str(second).encode(), self.cli("list").stdout)
        before = self.status(first)
        self.cli("-d", *self.command(first), failure=True)
        self.assertEqual(self.status(first)["app_pid"], before["app_pid"])
        result = self.cli("restart", first, management=True)
        after = self.running(first)
        self.assertNotEqual(before["url"], after["url"])
        self.assertIn(f"Preview: {after['url']}\n".encode(), result.stderr)
        self.gone(before["app_pid"], before["tunnel_pid"])
        expected = [str(self.cwd), ["a b", "$HOME; *", ""], "client", after["url"]]
        until(lambda: json.dumps(expected).encode() in self.cli("logs", first).stdout)
        self.cli("stop", first)
        self.gone(after["app_pid"], after["tunnel_pid"])
        self.assertEqual(self.status(first)["state"], "stopped")
        self.running(second)

    def test_restart_app(self):
        port = self.port()
        args = ["listen", "a b", "$HOME; *", ""]
        self.cli("-d", "--protocol", "ws", "--remote-port", 25083, *self.command(port, *args))
        observer = self.client("attach", port)
        follower = self.client("logs", port, "--follow")
        original = self.running(port, 1)
        url = "ws://127.0.0.1:25083"
        line = json.dumps([str(self.cwd), args, "client", url]).encode()
        def verify_output():
            read_until(observer.stdout, line)
            read_until(observer.stderr, b"app stderr")
            read_until(follower.stdout, line)
        verify_output()
        fds = Path(f"/proc/{self.daemon.pid}/fd")
        initial = len(list(fds.iterdir()))
        last = original
        for _ in range(5):
            result = self.cli("restart-app", port, management=True)
            self.assertEqual(result.stderr, f"Preview: {url}\n".encode())
            verify_output()
            self.gone(last["app_pid"])
            last = self.running(port, 1)
            self.assertEqual(last["tunnel_pid"], original["tunnel_pid"])
            self.assertEqual(last["url"], url)
            self.assertEqual(len(self.requests(port)), 1)
            self.assertFalse((self.root / f"shutdown-{port}").exists())
            self.assertLessEqual(len(list(fds.iterdir())), initial)
        self.assertEqual(self.cli("logs", port).stdout.count(line), 6)
        os.kill(last["app_pid"], signal.SIGKILL)
        self.assertEqual(observer.wait(timeout=TIMEOUT), 137)
        self.gone(last["app_pid"], original["tunnel_pid"])
        self.cli("restart-app", port, failure=True)
        self.assertEqual(len(self.requests(port)), 1)

    def test_restart_app_failures(self):
        for mode in ("missing", "exit", "conflict"):
            port = self.port()
            command = self.command(port)
            if mode == "missing":
                link = self.cwd / "temporary-command"
                link.symlink_to(self.cwd / "example")
                command[2] = str(link)
            self.cli("-d", *command)
            info = self.running(port)
            until(lambda: b"app stderr" in self.cli("logs", port).stdout)
            with socket.socket() as other:
                if mode == "missing":
                    link.unlink()
                elif mode == "exit":
                    (self.cwd / f"fail-{port}").touch()
                else:
                    other.bind(("127.0.0.1", port))
                    other.listen()
                result = self.cli("restart-app", port, failure=True)
                self.assertIn(b"restart failed", result.stderr)
                self.gone(info["app_pid"], info["tunnel_pid"])
                self.assertEqual(self.status(port)["state"], "failed")
                self.assertEqual(len(self.requests(port)), 1)

    def test_restart_app_concurrent(self):
        for action in ("stop", "disconnect", "tunnel"):
            port = self.port()
            self.cli("-d", *self.command(port, "hold"))
            info = self.running(port)
            until(lambda: b"app stderr" in self.cli("logs", port).stdout)
            client = self.client("restart-app", port)
            until((self.cwd / f"term-{port}").exists)
            self.assertEqual(self.status(port)["state"], "restarting")
            self.cli("restart-app", port, failure=True)
            self.cli("restart", port, failure=True)
            self.cli("-d", *self.command(port), failure=True)
            if action == "stop":
                stop = self.client("stop", port)
                until(lambda: self.status(port)["state"] == "stopping")
            elif action == "disconnect":
                client.kill()
            else:
                os.kill(info["tunnel_pid"], signal.SIGKILL)
            (self.cwd / f"release-{port}").touch()
            self.assertNotEqual(client.wait(timeout=TIMEOUT), 0)
            self.gone(info["app_pid"])
            if action == "disconnect":
                self.assertEqual(self.running(port)["tunnel_pid"], info["tunnel_pid"])
                self.cli("stop", port)
            elif action == "stop":
                self.assertEqual(stop.wait(timeout=TIMEOUT), 0)
            self.gone(info["tunnel_pid"])
            self.assertEqual(len(self.requests(port)), 1)

    def test_profile_and_protocol(self):
        explicit = self.port()
        profile_port = self.port()
        self.cli("-d", "--protocol", "ws", "--remote-port", 25083, *self.command(explicit))
        for _ in range(2):
            self.assertEqual(self.running(explicit)["url"], "ws://127.0.0.1:25083")
            self.cli("restart", explicit)
        self.assertEqual([forward for _, forward in self.requests(explicit)],
                         [f"25083:127.0.0.1:{explicit}"] * 3)
        profile = self.root / ".ssh/preview-port"
        self.addCleanup(profile.write_text, "0\n")
        profile.write_text("25084\n")
        self.cli("-d", "--protocol", "tcp", *self.command(profile_port))
        self.assertEqual(self.running(profile_port)["url"], "tcp://127.0.0.1:25084")

    def test_duplicate_start(self):
        port = self.port()
        args = ["-d", *self.command(port, mode="hold")]
        clients = [self.client(*args) for _ in range(2)]
        until(lambda: (self.root / f"ssh-{port}").exists())
        self.assertEqual(self.status(port)["state"], "starting")
        self.assertTrue(any(c.poll() is None for c in clients))
        (self.root / f"release-{port}").touch()
        results = [c.communicate(timeout=TIMEOUT) for c in clients]
        self.assertEqual(sum(c.returncode == 0 for c in clients), 1, results)
        self.assertEqual(len(self.requests(port)), 1)
        self.running(port)

    def test_existing_listener(self):
        port = self.port()
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", port))
            listener.listen()
            self.cli("-d", *self.command(port), failure=True)
            self.assertFalse((self.root / f"ssh-{port}").exists())
        self.cli("-d", *self.command(port))
        self.running(port)

    def test_killed_session(self):
        killed = self.port()
        terminated = self.port()
        for port, sig in [(killed, signal.SIGKILL), (terminated, signal.SIGTERM)]:
            client = self.client(*self.command(port))
            read_until(client.stderr, b"Preview: ")
            info = self.running(port, 1)
            os.killpg(client.pid, sig)
            client.wait(timeout=TIMEOUT)
            after = self.running(port)
            self.assertEqual(after["app_pid"], info["app_pid"])
            self.assertEqual(after["tunnel_pid"], info["tunnel_pid"])

    def test_terminal(self):
        hangup = self.port()
        detach = self.port()
        interrupt = self.port()
        for port, key in [(hangup, None), (detach, b"\x1d"), (interrupt, b"\x03")]:
            args = [*CLI, *map(str, self.command(port))]
            pid, master = pty.fork()
            if pid == 0:
                os.chdir(self.cwd)
                os.execve(PYTHON, args, self.client_env)
            try:
                read_until(master, b"app stderr")
                info = self.running(port, 1)
                if key is None:
                    os.close(master)
                    master = None
                else:
                    os.write(master, key)
                until(lambda: os.waitpid(pid, os.WNOHANG)[0])
                pid = None
                if key == b"\x03":
                    self.gone(info["app_pid"], info["tunnel_pid"])
                else:
                    self.running(port)
            finally:
                if master is not None:
                    os.close(master)
                if pid is not None:
                    os.kill(pid, signal.SIGKILL)
                    os.waitpid(pid, 0)

    def test_observers(self):
        port = self.port()
        self.cli("-d", *self.command(port))
        observers = [self.client("attach", port) for _ in range(2)]
        for observer in observers:
            read_until(observer.stderr, b"app stderr")
            read_until(observer.stdout, b"client")
        follower = self.client("logs", port, "--follow")
        read_until(follower.stdout, b"app stderr")
        # Publish atomically so the application cannot observe an empty file.
        event = self.cwd / "pending"
        event.write_text("live event")
        event.rename(self.cwd / f"event-{port}")
        for observer in [*observers, follower]:
            read_until(observer.stdout, b"live event")
        follower.send_signal(signal.SIGINT)
        self.assertEqual(follower.wait(timeout=TIMEOUT), 0)
        self.running(port, 2)
        tail = self.cli("logs", port, "--tail", 1).stdout
        self.assertIn(b"live event", tail)
        self.assertNotIn(b"app stderr", tail)
        self.cli("stop", "--all")
        for observer in observers:
            observer.wait(timeout=TIMEOUT)

    def test_high_volume(self):
        port = self.port()
        self.cli("-d", *self.command(port, "flood", mode="flood"))
        slow = self.client("attach", port)
        self.running(port, 1)
        (self.root / f"go-{port}").touch()
        until(lambda: b"flood complete" in self.cli("logs", port, "--tail", 1).stdout)
        slow.kill()
        slow.wait(timeout=TIMEOUT)
        self.running(port)
        logs = self.cli("logs", port).stdout
        self.assertIn(b"flood complete", logs)
        self.assertNotIn(b"00000 " + b"x" * 100, logs)
        self.assertLess(len(logs), 8 * 1024 * 1024)

    def test_stubborn_tunnel(self):
        port = self.port()
        self.cli("-d", *self.command(port, mode="stuck"))
        info = self.running(port)
        self.cli("stop", port)
        self.gone(info["app_pid"], info["tunnel_pid"])
        self.assertEqual((self.root / f"shutdown-{port}").read_bytes(), b"\x03")

    def test_tunnel_failure(self):
        port = self.port()
        client = self.client(*self.command(port, "child"))
        read_until(client.stderr, b"app stderr")
        info = self.running(port, 1)
        child = self.cwd / f"child-{port}"
        until(child.exists)
        os.kill(info["tunnel_pid"], signal.SIGKILL)
        self.assertNotEqual(client.wait(timeout=TIMEOUT), 0)
        self.gone(info["app_pid"], int(child.read_text()))
        failed = self.status(port)
        self.assertEqual(failed["state"], "failed")
        self.assertTrue(failed["reason"])

    def test_startup_failures(self):
        failed = self.port()
        different = self.port()
        missing = self.port()
        result = self.cli("-d", *self.command(failed, mode="fail"), failure=True)
        self.assertIn(b"relay refused forwarding", result.stderr)
        self.cli("-d", "--remote-port", 25083, *self.command(different, mode="different"), failure=True)
        self.command(missing)
        self.cli("-d", missing, "--", "missing-command", failure=True)
        for port in [failed, different, missing]:
            self.gone(self.requests(port)[0][0])
            self.cli("-d", *self.command(port))
            self.running(port)

    def test_invalid_requests(self):
        port = self.port()
        for args in [(8888,), (0, "--", "true"), (65536, "--", "true"),
                     ("--remote-port", 80, port, "--", "true")]:
            self.assertIn(b"usage:", self.cli(*args, failure=True).stderr)
        self.assertEqual(stat.S_IMODE(self.sock.stat().st_mode), 0o600)
        start = dict(op="start", port=port, env=self.client_env, cwd=str(self.cwd),
                     command=["true"], protocol=None, remote_port=None, detach=True)
        for request in [b"invalid JSON", b"[]", json.dumps(dict(start, port=0)).encode(),
                        json.dumps(dict(start, command=[])).encode()]:
            with socket.socket(socket.AF_UNIX) as peer:
                peer.settimeout(TIMEOUT)
                peer.connect(str(self.sock))
                peer.sendall(request + b"\n")
                self.assertEqual(json.loads(peer.makefile("rb").readline())["type"], "error")
        self.cli("list")

    def test_z_shutdown(self):
        first = self.port()
        second = self.port()
        jobs = []
        for port in [first, second]:
            self.cli("-d", *self.command(port, "child"))
            info = self.running(port)
            child = self.cwd / f"child-{port}"
            until(child.exists)
            jobs.extend([info["app_pid"], info["tunnel_pid"], int(child.read_text())])
        self.shutdown()
        self.gone(*jobs)
        result = self.cli("list", failure=True)
        self.assertIn(b"preview.service", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
