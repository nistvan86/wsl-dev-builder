# Ubuntu 24.04 development image builder

Build reusable Ubuntu 24.04 developer and agent images for WSL 2 and Incus. Both targets use the same Linux provisioner and package modules. Images use `ubuntu` (UID/GID 1000), run systemd, and include build-time tooling and isolation checks.

## Choose a platform

- [WSL 2 guide](docs/wsl2.md) covers Windows prerequisites, `.wsl` builds, distro installation, and optional Windows scratch and interop.
- [Incus guide](docs/incus.md) covers building container images, publishing directly or exporting an archive, launching and onboarding, and optional SSH access for Codex Desktop.

See [example-distros.txt](etc/example-distros.txt) for project-specific recipes.

## Packages and onboarding

The default modules are `github`, `nodejs`, `codex`, and `git-completion`. The default Ubuntu utilities are `build-essential`, `g++`, `git`, `gh`, `make`, `mc`, `wget`, `curl`, `pkg-config`, `openssh-client`, and `htop`.

Modules live under [`packages/`](packages/). Select them as `name` or `name:version` where a module supports version selection. Dependencies are resolved automatically. For example, selecting `codex` also installs `nodejs`, which provides Node.js LTS through nvm.

Selected modules can add first-shell onboarding prompts. GitHub and Codex authentication takes place inside each running instance as `ubuntu`, and reusable images contain no credentials.

Add `codex-node` with `-AddPackages codex-node` on WSL or `--add-package codex-node` on Incus. It pulls in `codex` and `nodejs`. In non-interactive shells with `~/.local/bin` on PATH, `node`, `npm` and `npx` resolve the current NVM default without loading `.bashrc`. The `local-node` skill guides Codex to prefer project scripts and installed tools.

Both `codex-node` and `codex-preview` add guidance to the `ubuntu` user's `~/.codex/AGENTS.md` for their own skills. These conventions apply only inside the instance and stay out of project files and CI.

Add `preview` to share a running service over the LAN, or `codex-preview` to include the wrapper and a user-level Codex skill for sharing preview links. The [LAN preview guide](docs/preview.md) covers sish host setup and per-instance authorization.

Add the optional `codex-remote` module with `-AddPackages codex-remote` on WSL or `--add-package codex-remote` on Incus. It depends on `codex`. Sign in to Codex during onboarding to connect the instance. After onboarding succeeds, systemd starts Codex Remote Control as `ubuntu` and starts it again on subsequent instance boots. View startup and connection status inside the instance with `journalctl -b -u codex-remote-control.service`.
