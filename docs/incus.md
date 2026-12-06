# Incus guide

[Project overview](../README.md)

## Build an image

On a host with Bash, GNU tar and a configured Incus CLI, run:

```bash
./build-incus.sh --image-name ubuntu-agent
```

The builder uses `images:ubuntu/24.04` and the `default` project on the `local` remote. That project needs a profile with a root disk and networking. The staging container needs outbound access to Ubuntu package mirrors and any selected module's download hosts. Use a staging profile and base image free of host mounts, injected credentials and cloud-init user data. When overriding `--base-image`, use a trusted Ubuntu 24.04 container image.

The [shared defaults](../README.md#packages-and-onboarding) apply unless overridden. Pass repeatable `--package NAME[:VERSION]` or `--base-utility NAME` options to replace the corresponding defaults. Use `--no-packages` for a base-utilities-only image, or `--add-package` and `--add-base-utility` to extend the defaults.

```bash
./build-incus.sh --image-name ubuntu-agent-tools --remote local --project default \
  --profile default --package codex --add-base-utility jq
```

Run `./build-incus.sh --help` for storage, network, cluster member and output directory overrides. Relative output directories resolve from the script's directory. The builder validates systemd, the `ubuntu` account, isolation and fresh-shell tooling, then exports a unified archive to `dist/<image-name>.tar.gz` by default. Incus image properties record the base image reference, resolved modules and selected utilities. Existing archives are preserved. The builder removes its uniquely named staging container and temporary published image. Incus manages its shared base-image cache.

## Publish directly to Incus

To publish a private template directly in Incus and skip the local archive, run `./build-incus.sh --publish --image-name ubuntu-agent`. Launch from `local:ubuntu-agent` without importing an archive. With `--replace-published`, the builder preserves the previous image under a backup alias and assigns `ubuntu-agent` to the new image. Existing instances keep their current filesystems.

## Launch and onboard

If you exported an archive, import it before launch. The launch helper starts an unprivileged container with the guest API disabled and prints the command to open the first Ubuntu shell:

```bash
incus image import dist/ubuntu-agent.tar.gz local: --alias ubuntu-agent
./launch-incus.sh ubuntu-agent agent-dev
```

The helper defaults to the `default` project and the `local` instance remote. An unqualified image is looked up on the instance's remote. Pass `--project PROJECT` or qualify either name with `REMOTE:` as needed. The helper adds an AppArmor rule that allows signals to peers in the same container with a stacked profile label. Pass `--no-stacked-peer-signals` before the image name to omit that rule.

Register the Ubuntu shell shortcut once in your Incus client configuration, then open a shell:

```bash
incus alias add devshell 'exec @ARGS@ -- su -l ubuntu'
incus devshell local:agent-dev
```

The first interactive Ubuntu shell runs the onboarding launcher before showing the prompt. It offers GitHub and Codex sign-in when those modules are selected, records completion after the launcher succeeds, and retries on the next interactive shell after a failure. To rerun sign-in deliberately, use `/usr/local/bin/onboard-agent-distro` from the Ubuntu shell.

Use `incus shell local:agent-dev` for a root shell. For a project other than `default`, pass `--project` to the Incus command.

Incus images configure the Ubuntu Pro APT pre-update hook to start its background services with `--no-ask-password`. This lets `apt-get update` run from an interactive root shell on hosts where AppArmor blocks cleanup of systemd's TTY password helper.

Removing the build-only capabilities package also removes Ubuntu packages that depend on it, including `iproute2` and Netplan in the tested base image. The default Incus profile provides networking to the resulting container.

This workflow was exercised with Incus 6.0.5 client and server on a local daemon. It covers system containers. The build, import and launch commands use the configured Incus client connection. The launch profile and instance options determine which host devices or services the running container can access.

## Optional SSH access

Include the `openssh-server` module in an Incus build:

```bash
./build-incus.sh --image-name ubuntu-agent-ssh --add-package openssh-server
```

The module leaves SSH disabled and removes the staging server's host keys. After importing and starting an instance from that image, authorize a public key from the Incus client machine:

```bash
./enable-incus-ssh.sh agent-dev ~/.ssh/id_ed25519.pub
```

The helper streams one OpenSSH public key over `incus exec`. It accepts a remote-qualified instance name and an optional `--project PROJECT` before the instance name. Use the public key for the desktop's SSH identity. The private key stays on the desktop, and the container needs no host filesystem mount. The helper generates host keys on first use and enables key-only SSH for `ubuntu`. Running it again replaces that instance's authorized key.

After key setup, the helper prints a `Host` entry for `~/.ssh/config`. On an interactive terminal it asks before appending, and skips aliases already listed in that file. For local Incus instances it uses `<instance>.incus`. Pass `--hostname HOST` to override that or to print an entry for a named Incus remote. If the matching private-key file is next to the public key, the entry includes its path. Run the helper on the desktop or copy the entry there if Codex runs on a different machine.

From the desktop, verify the host fingerprint and your SSH login. Complete Codex authentication in the instance's interactive Ubuntu shell if needed. Connect through **Settings → Connections**. See the [Codex remote connections guide](https://learn.chatgpt.com/docs/remote-connections#connect-to-an-ssh-host).
