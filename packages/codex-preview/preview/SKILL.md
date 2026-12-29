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

For a review that lasts only for the current session, keep the wrapper running in a persistent terminal. For a preview that must survive logout, use a systemd user service.

## Survive logout

Check `loginctl show-user "$(id -un)" -p Linger` and `systemctl --user status`. If lingering is disabled, ask the instance administrator to enable it for this user with `loginctl enable-linger USER`. A user service can stop at logout without lingering.

Use a unique unit name and the project's working directory. Pass the shell's PATH so the service can find the selected runtime. This transient service restarts the app and tunnel together after a failure.

```bash
systemd-run --user --unit=my-app-preview --collect --working-directory="$PWD" \
  --setenv="PATH=$PATH" --property=Restart=on-failure --property=RestartSec=5s \
  /usr/local/bin/preview 3000 -- npm run dev -- --host 127.0.0.1 --port 3000
```

For a stable link across retries, add `--remote-port PORT` before the local port only when the relay supports requested ports and a port is available for this preview. Otherwise, check the latest URL after each restart. Use an enabled user unit if the user also wants the preview to start at boot.

Read the current invocation's `Preview:` line from the journal. Give the user the unit name and stop it with `systemctl --user stop my-app-preview.service` when the review ends.

```bash
id=$(systemctl --user show my-app-preview.service -p InvocationID --value)
journalctl --user "_SYSTEMD_INVOCATION_ID=$id" -o cat --no-pager | grep -F 'Preview: '
```

## Share the link

Read the actual address from the wrapper's `Preview:` line on stderr or in the journal. The child receives the same address in `PREVIEW_URL`. Check that the service is ready before sharing it.

Use that address as the base for the user's link. Append the relevant route, query, or fragment and preserve the announced scheme, host, and port. For a TCP client, give the announced endpoint and any required client command. Refresh the link after every restart.

If the tunnel fails, report the error and the missing setup step. For a missing profile, ask the host operator to configure `preview-setup` and authorize the instance's public key. Avoid sharing a guessed address or the instance's localhost URL.
