---
name: preview
description: Use whenever you start a server or other port-listening process for the user to inspect, test, or interact with from outside this dev instance. Covers web apps, demos, APIs, WebSockets, and custom TCP services.
---

# Share a running service

Run the service under `preview` whenever the user needs to reach it. Keep the service on instance loopback and use the same local port in the wrapper and the service command.

```bash
preview 3000 -- npm run dev -- --host 127.0.0.1 --port 3000
```

Use `--protocol ws` for WebSockets and `--protocol tcp` for other TCP clients. HTTP is the default for LAN tunnels. The option sets the URL scheme. The application handles the protocol.

Keep the wrapper running in a persistent session during the review. Read the actual address from the `Preview:` line on stderr. The child receives the same address in `PREVIEW_URL`. Check that the service is ready before sharing it.

Use that address as the base for the user's link. Append the relevant route, query, or fragment and preserve the announced scheme, host, and port. For a TCP client, give the announced endpoint and any required client command. Refresh the link after every restart.

If the tunnel fails, report the error and the missing setup step. For a missing profile, ask the host operator to configure `preview-setup` and authorize the instance's public key. Avoid sharing a guessed address or the instance's localhost URL.
