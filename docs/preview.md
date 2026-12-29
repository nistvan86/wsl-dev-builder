# LAN previews for development instances

Run `preview` inside the instance to share a loopback service through sish on a Linux host. The instance opens an outbound SSH connection. Sish assigns a LAN port for the lifetime of the tunnel. Anyone who can reach that port can use the service. SSH keys control who can open tunnels.

## Select the image module

Use `preview` for the wrapper and setup command. Use `codex-preview` to include both tools, Codex and the `preview` skill in `~/.agents/skills/preview/SKILL.md` for `ubuntu`. The skill tells Codex to run services intended for user review under the wrapper and build links from the announced address.

```bash
./build-incus.sh --image-name ubuntu-preview --add-package codex-preview
```

For WSL, use `-AddPackages codex-preview` with `build.ps1`. Both platforms need a route to the sish SSH listener. The host examples below use Incus. For WSL, use a reachable Linux relay and supply its public host key to `preview-setup` as `ubuntu`.

## Prepare the Linux host once

Use a regular account with a systemd user manager. Find the bridge address for SSH and the LAN address for visitors. For example, on a host with `incusbr0` and `eno1`, run these commands.

```bash
ip -br -4 addr show incusbr0
ip -br -4 addr show eno1
ss -ltn
```

The example uses `10.229.242.1` on the bridge and `192.168.0.120` on the LAN. Replace both with your addresses. Reserve the LAN address so it stays stable. Check that the ports below are available.

Install the [sish v4.2.1 Linux amd64 release](https://github.com/antoniomika/sish/releases/tag/v4.2.1) on an x86-64 host. The wrapper uses this release's JSON announcements. For another architecture, select the matching archive and digest from the [release checksums](https://github.com/antoniomika/sish/releases/download/v4.2.1/sish-4.2.1-checksums.txt).

```bash
(
  set -euo pipefail
  work=$(mktemp -d)
  trap 'rm -rf -- "$work"' EXIT
  cd "$work"
  archive=sish-4.2.1.linux-amd64.tar.gz
  curl -fsSLO "https://github.com/antoniomika/sish/releases/download/v4.2.1/$archive"
  echo "0c0546c0ee8a9d7757988931d3de7b75fdea15ca4c3391b34d89de737abf4508  $archive" | sha256sum -c -
  tar -xzf "$archive"
  install -Dm755 sish-4.2.1.linux-amd64/sish "$HOME/.local/bin/sish"
)
```

For a new installation, create the host identity once. Keep the public half outside the private key directory. On an existing relay, reuse the existing host key and skip this step.

```bash
(
  set -euo pipefail
  umask 077
  mkdir -p ~/.config/systemd/user
  mkdir ~/.config/sish
  cd ~/.config/sish
  mkdir keys pubkeys
  ssh-keygen -q -t ed25519 -N '' -f keys/host_ed25519 -C sish-host
  mv keys/host_ed25519.pub .
)
```

Save the following as `~/.config/systemd/user/sish.service`. The SSH listener accepts connections on the bridge. The TCP listener binds to the LAN address and `--domain` tells sish which address to announce. The HTTP listener stays on loopback.

```ini
[Unit]
Description=sish LAN previews for Incus
StartLimitIntervalSec=0

[Service]
Type=exec
WorkingDirectory=%h/.config/sish
ExecStart=%h/.local/bin/sish \
    --ssh-address=10.229.242.1:2222 \
    --authentication=true \
    --authentication-keys-directory=pubkeys \
    --private-keys-directory=keys \
    --http-address=127.0.0.1:28080 \
    --domain=192.168.0.120 \
    --tcp-address=192.168.0.120 \
    --force-tcp-address \
    --bind-random-ports \
    --port-bind-range=25000-25099 \
    --tcp-aliases=false \
    --sni-proxy=false
Restart=on-failure
RestartSec=5
UMask=0077
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=default.target
```

Allow TCP port `2222` from the instance network to the bridge address and TCP ports `25000–25099` from the intended LAN clients to the LAN address. If your firewall already permits these connections, skip the rules. For UFW, substitute your actual interface names and trusted client subnet.

```bash
sudo ufw allow in on incusbr0 from 10.229.242.0/24 to 10.229.242.1 port 2222 proto tcp
sudo ufw allow in on eno1 from 192.168.0.0/24 to 192.168.0.120 port 25000:25099 proto tcp
```

Enable the service. If it should run before login and after logout, enable lingering for this account.

```bash
sudo loginctl enable-linger "$USER"
systemctl --user daemon-reload
systemctl --user enable --now sish.service
systemctl --user status sish.service
```

## Authorize each instance after launch

Run this on the Incus host, replacing `dev` with the instance name. Use the bridge address from the unit above. The command passes the trusted host **public** key to the instance. The instance generates its own key under `~/.ssh` and returns only its public key. The wrapper uses a separate SSH profile with strict host key checking.

```bash
(
  set -euo pipefail
  instance=dev
  key=$(incus exec "$instance" --mode=non-interactive --user 1000 --group 1000 \
    --env HOME=/home/ubuntu --cwd /home/ubuntu -- preview-setup 10.229.242.1 \
    < ~/.config/sish/host_ed25519.pub)
  printf '%s\n' "$key" > ~/.config/sish/pubkeys/"$instance".pub
)
```

Sish watches the public key directory. Allow a few seconds for the key to load. For a different SSH port, pass `--port PORT` to `preview-setup`. On an existing instance with a preview profile, reuse its `~/.ssh/preview_ed25519.pub` for authorization. To revoke access, remove that instance's public key from `pubkeys`. Existing sessions can remain active until they close.

## Try a preview

Inside the instance, run the following in a directory containing only files you want to share.

```bash
preview 3000 -- python3 -m http.server 3000 --bind 127.0.0.1
```

Open the address printed after `Preview:` from a LAN client. The child receives the same base URL in `PREVIEW_URL`. Append the app's route when sharing a link. Each launch can assign a different port. Use `--protocol ws` or `--protocol tcp` before the port to change the URL scheme. The tunnel forwards TCP bytes in all three cases.

Ctrl+C stops the foreground service and closes the tunnel. If the tunnel drops, the wrapper hangs up the app's terminal. Keep the app in the foreground so it responds to hangup.

## Keep a preview running after logout

The SSH profile checks the relay every 15 seconds and disconnects after three unanswered checks. To recover from a disconnect, run the wrapper in a systemd user service with `Restart=on-failure` and `RestartSec=5s`. Enable lingering for the instance user with `loginctl enable-linger ubuntu` as root. The service restarts the app and tunnel together.

To keep the same URL on retry, replace `--bind-random-ports` with `--bind-random-ports=false` in the sish unit and restart sish when no other tunnels are active. Keep the allowed range above and leave `--force-requested-ports` off so that automatic port requests still work. Use an available port from that range in the service command.

```ini
ExecStart=/usr/local/bin/preview --remote-port 25057 3000 -- /path/to/your-server
```

The wrapper checks the announced port before starting the app. If the port is busy, the service retries until it becomes available. Ordinary previews still request an automatic port. Stop the service explicitly with `systemctl --user stop NAME.service` when the review ends.

If SSH fails, check `journalctl --user -u sish.service -n 50` on the host. For a host key mismatch, verify the host identity before replacing the pin. If the URL appears but the page fails to load, check the app on instance loopback, then check the LAN firewall and the announced address.
