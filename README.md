# vm-autodeploy

Auto-deploy apps on shared Linux VMs whenever their GitHub branch moves. No Docker, no CI runner, no inbound webhook. A systemd timer polls git, builds into release dirs, swaps a symlink, restarts units one at a time with health checks, and rolls back automatically. Runs as non-root.

## How it works

A per-project systemd timer polls the branch. When the branch tip changes, it builds the new commit into its own release directory and switches a symlink to it. It then restarts the app's systemd units one at a time, checking health after each. If a health check fails, it rolls back automatically and marks that commit as rejected. One script serves every project; each project has its own config file. The script never runs as root.

**Status:** specification only. See [docs/PLAN.md](docs/PLAN.md).

## License

[MIT](LICENSE)
