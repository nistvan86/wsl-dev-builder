---
name: preview
description: Use when starting a server or other port-listening process for the user to inspect, test, or interact with from outside this dev instance.
---

# Share a service

Launch the service under `preview` on loopback, using the same port for the wrapper and application. For agent sessions, start detached so the daemon owns the app and tunnel after the execution session ends.

```bash
preview -d 3000 -- npm run dev -- --host 127.0.0.1 --port 3000
preview status 3000
preview logs 3000
```

Read the actual `Preview: <url>` announcement on stderr. Verify application readiness separately on loopback before sharing the URL. The child receives the same base URL in `PREVIEW_URL`. Append the relevant route, query or fragment to the announced address. Use `--protocol ws` or `--protocol tcp` before the local port for other URL schemes.

Use `preview list` to discover current URLs and `preview logs PORT --follow` to observe output. `preview attach PORT` follows output too. In an attached terminal Ctrl+] detaches and Ctrl+C stops the preview. Ctrl+C during log following leaves the preview running.

`preview restart PORT` restarts the app and tunnel together. Check the new announcement because the URL may change. `preview stop PORT` stops both processes when the review ends.

If startup fails, inspect `systemctl --user status preview.service`, `journalctl --user -u preview.service -n 50`, and the preview logs. Missing SSH setup requires the host operator to authorize the instance's public key. Do not invent a URL or share a localhost link.
