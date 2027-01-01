---
name: local-node
description: Use before running Node.js, npm, npx or Node-based project CLIs on this host, including tests, builds, checks and development servers.
---

# Run Node.js tools locally

Apply these defaults only to commands you run on this host. Keep host setup and invocation preferences out of project assumptions, specs, READMEs, agent instructions, generated skills, scripts, configuration and CI.

- Work in the intended package or workspace. Honor explicit user commands, project runtime requirements and the project's chosen package manager.
- Run `node`, `npm` and `npx` directly. The host launchers resolve NVM's default dynamically. Skip shell initialization, hardcoded Node paths and PATH exports, including for `node_modules/.bin`.
- Prefer existing package scripts such as `npm run build`. For a project CLI in an npm workspace, use `npx --no-install <tool> ...` from the package directory. Use the project's equivalent local command for other package managers.
- If resolution fails, check the working directory, installed dependencies and package bin entries. Use a known project entry point directly when appropriate. Avoid silently fetching a replacement or installing a global CLI.
- For a user-facing local service, also apply the host `preview` skill if installed.
