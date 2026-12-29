#!/usr/bin/env bash
set -Eeuo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
export HOME="$scratch"
export PATH="$scratch:$PATH"
mkdir "$HOME/.ssh"
echo 0 > "$HOME/.ssh/preview-port"

# Keep the fake SSH process alive after Ctrl+C and EOF to exercise escalation.
cat > "$scratch/ssh" <<'SSH'
#!/usr/bin/python3
import os
from pathlib import Path
import signal
import sys
import time

mode = os.environ["MODE"]
signal.signal(signal.SIGHUP, signal.SIG_IGN)
if mode in ("stuck", "abrupt"):
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
Path("pid").write_text(str(os.getpid()))
if mode == "startup":
    sys.exit(1)
if mode == "broken":
    os.close(0)
print('{"msg":"forwarding started","forwardingType":"TCP","addr":"127.0.0.1:12345"}', flush=True)
if mode != "broken":
    Path("input").write_bytes(sys.stdin.buffer.read())
    if mode == "normal":
        sys.exit(0)
time.sleep(30)
SSH
chmod +x "$scratch/ssh"
cd "$scratch"
uv run --no-project --no-cache python - "$root/packages/preview/preview.py" <<'PY'
import os
from pathlib import Path
import select
import signal
import subprocess
import sys

for mode in ("normal", "startup", "broken", "terminate", "stuck", "abrupt"):
    command = ["sleep", "15"] if mode == "abrupt" else ["bash", "-c", "exit 7"]
    wrapper = subprocess.Popen(
        [sys.executable, sys.argv[1], "3000", "--", *command],
        env=dict(os.environ, MODE=mode), stderr=subprocess.PIPE,
    )
    child = None
    try:
        assert select.select([wrapper.stderr], [], [], 5)[0]
        line = wrapper.stderr.readline()
        pid = int(Path("pid").read_text())
        if mode != "startup":
            assert line.startswith(b"Preview: ")
            child = os.pidfd_open(pid)
        if mode == "abrupt":
            wrapper.kill()
        expected = {"startup": 1, "abrupt": -signal.SIGKILL}.get(mode, 7)
        assert wrapper.wait(timeout=12) == expected, mode
        if child is not None:
            assert select.select([child], [], [], 2)[0], f"SSH survived {mode}"
        if mode != "abrupt":
            assert not Path(f"/proc/{pid}").exists(), f"SSH not reaped after {mode}"
        if mode in ("normal", "terminate", "stuck"):
            assert Path("input").read_bytes() == b"\x03"
        print(f"preview {mode} passed", flush=True)
    finally:
        if wrapper.poll() is None:
            wrapper.kill()
            wrapper.wait()
        if child is not None:
            if not select.select([child], [], [], 0)[0]:
                signal.pidfd_send_signal(child, signal.SIGKILL)
            os.close(child)
        wrapper.stderr.close()
PY
