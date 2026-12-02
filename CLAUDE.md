# vm-autodeploy

Git-poll auto-deploy for Node.js apps on shared Ubuntu VMs, built on systemd and bash. **The spec is [docs/PLAN.md](docs/PLAN.md). Read it fully before writing code.** It is the source of truth; if code and spec disagree, fix one of them on purpose and say which.

## Hard constraints
- Use only bash 5, git, the ssh client, curl, flock, timeout, logger, tar, sudo and systemd, plus what Ubuntu's base system already ships (coreutils, util-linux `setsid`, procps `pgrep`/`ps`, `sed`, `gzip`). No Docker, no Python/Node in the tool itself, no new dependencies.
- Targets are Ubuntu 24.04+ (bash 5, git ≥2.40, systemd ≥250). Don't support older distros such as RHEL 7.
- `deploy.sh` never runs as root. Each project has its own deploy user. Root is used only for the per-unit `systemctl restart` sudoers whitelist, and by the operator CLI `vm-autodeploy`, which only dispatches: it runs `deploy.sh` as `deploy-<p>` (`sudo -u`), pipes manual-run output to `logger`, and runs `journalctl` with fixed matches. It never sources a conf or reads a project's state.
- No `set -x`. The tool never puts secrets in argv or in its own log lines. Build and hook output is masked for common patterns only (PLAN §4); a project must not print other secrets.

## Build order (TDD)
1. `test/test.sh` and `test/stubs/`. Cases are in PLAN §12. The tests should fail first.
2. `deploy.sh` until the tests pass.
3. `install.sh`, the systemd units, `examples/`, `known_hosts`, `node-versions.sha256`.
4. `README.md` (operator guide).

## Conventions
- Indent with tabs. `set -Eeuo pipefail`. Quote everything. Keep functions small and give each a one-line comment.
- `shellcheck -x deploy.sh install.sh vm-autodeploy test/test.sh` must be clean.
- Run tests with `bash test/test.sh`. On macOS, use Homebrew bash (`/opt/homebrew/bin/bash`), since the system bash is 3.2. GNU tools may be needed (`brew install coreutils flock`); detect and skip with a clear message rather than misbehave.
- Commits use conventional commits (`feat:`, `fix:`, `test:`, `docs:`). No Claude attribution lines.

## Safety
- Never read `.env*`, keys, `*.my.cnf` or other secret files.
- **This repo is public.** Never commit real hostnames, IPs, domains, internal repo names, ports, usernames, file paths from real servers, or real project confs. Examples use placeholders (`<org>`, `my-api`, ports 3001+). Real confs stay on the VMs or in a private runbook.
- This repo only builds the tool. Installing it on VMs happens outside this repo, from a private ops runbook. Don't SSH to VMs from here.
