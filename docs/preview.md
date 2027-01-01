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

## Install or upgrade an existing instance

The image modules install the daemon, CLI, setup command and user service automatically. Select `preview` for the tools or `codex-preview` for the tools and agent skill. The installer enables lingering for `ubuntu` so its service can run after logout. Check it with

```bash
loginctl show-user ubuntu -p Linger
```

For an in-place upgrade, first stop any legacy per-preview services and disable their units. Replace `NAME` with each legacy unit name, and remove its user unit file if one was created. Also stop any legacy foreground wrappers before installing the new version.

```bash
systemctl --user disable --now NAME.service
systemctl --user daemon-reload
```

From the project checkout, as root, install the dependencies and provision the service. Changes to the daemon or its unit restart the service and stop running previews.

```bash
apt-get update
xargs -r apt-get install -y -- < packages/preview/system-packages.txt
bash packages/preview/provision.sh
```

Refresh the agent skill separately if installed:

```bash
bash packages/codex-preview/provision.sh
```

The existing SSH identity, host pin and preview profile remain in place. To remove the installation, run as root:

```bash
bash /usr/local/lib/wsl-dev-builder/preview/uninstall.sh
```

Uninstall preserves SSH profiles and lingering. The optional `--disable-linger` flag also disables lingering for `ubuntu` and can affect other user services. Remove `~/.agents/skills/preview` as `ubuntu` if the skill is no longer needed.

An existing relay needs no changes. For an existing customized SSH profile, reuse its public key for authorization. Repeating `preview-setup` with the same generated profile and pin returns the existing key. Conflicting profiles are left unchanged.

The installer enables the user service and starts it when systemd is available. The setup command also verifies the service and lingering.

## Run and manage previews

The daemon launches each application and its SSH tunnel as one unit. If either exits, the other is stopped. Client disconnects leave the unit running. The daemon stops its previews on shutdown or failure, and a daemon restart or host reboot does not restore them. Individual previews do not restart automatically.

```bash
preview 3000 -- python3 -m http.server 3000 --bind 127.0.0.1
preview --protocol ws 3000 -- /path/to/server
preview --remote-port 25057 -d 3000 -- /path/to/server
preview -d 3000 -- /path/to/server
preview list
preview status 3000
preview attach 3000
preview logs 3000 --tail 100
preview logs 3000 --follow
preview restart-app 3000
preview restart 3000
preview stop 3000
preview stop --all
```

Use `--detach` in place of `-d` for detached startup. Commands after `--` are passed directly to the application. To use shell syntax, explicitly launch a shell as the child command.

Foreground startup attaches by default. Application stdout and stderr retain their stream identity. Attachment is output-only. Ctrl+C stops the preview. Ctrl+] detaches in an interactive terminal. Closing the terminal or terminating the client detaches. Ctrl+C during log following only stops the log client. Detached startup waits for process launch and tunnel establishment. Check application readiness separately.

The CLI announces `Preview: <actual-url>` on stderr after startup and either kind of restart. The application receives that URL in `PREVIEW_URL`. Append the app's route when sharing a link. The default URL scheme is HTTP. `--protocol ws` and `--protocol tcp` change the displayed scheme while forwarding TCP bytes. Requested remote ports depend on relay availability. Startup fails if the relay assigns a different port than explicitly requested.

### Restart during development

Use `preview restart-app 3000` to reload a running application while keeping bookmarks and browser storage tied to the same origin. The daemon stops the old application tree before launching the replacement with the original command, arguments, working directory and environment. SSH stays connected throughout. The remote port, URL and `PREVIEW_URL` stay the same. Attached clients and log followers continue across the restart. Existing application connections can drop and requests can fail briefly. Verify readiness again after launch.

During the `restarting` state, a second restart is rejected and an explicit stop cancels replacement. If replacement fails, the daemon closes the tunnel and records the error in `preview status 3000` and `preview logs 3000`. The command checks for immediate exit, but a later crash still ends the preview. There are no automatic retries.

Use `preview restart 3000` to recreate both the application and tunnel, including after a preview has ended while its configuration is still in memory. This reuses the original forwarding settings and may assign a different URL.

Use `preview list --json` or `preview status 3000 --json` for automation. For Codex, start detached, verify the application is ready on loopback, inspect status and logs, and share the current announced URL. Stop previews when the review ends.

## Operation and troubleshooting

The daemon supports 32 active previews and retains up to 16 recently ended previews. Each preview retains up to 512 KiB or 2,048 output chunks, whichever is reached first. Logs default to the last 100 lines. The daemon limits connections to 64 and disconnects slow observers. Logs and restart configuration live in memory and disappear when the daemon stops.

```bash
systemctl --user status preview.service
journalctl --user -u preview.service -n 50
preview status 3000
preview logs 3000
```

For noninteractive shells without a user bus address, run the following as `ubuntu` and verify lingering if the manager is unavailable.

```bash
export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
export DBUS_SESSION_BUS_ADDRESS=${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}
systemctl --user status preview.service
```

For SSH failures, check the host's `journalctl --user -u sish.service -n 50` and the instance's authorized public key. Verify the host identity before replacing a mismatched pin. If the URL appears but the app fails to load, check the app on instance loopback and the LAN firewall and announced address. The daemon uses cgroup v2 delegation for process cleanup and requires systemd support for `DelegateSubgroup=manager` (systemd 255 or newer).

The checkout includes `tests/preview.sh` for local checks and `tests/preview-systemd.sh` for systemd integration checks. Review their prerequisites before running them in a test instance.
