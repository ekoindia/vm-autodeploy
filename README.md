# vm-autodeploy

Auto-deploy apps on shared Linux VMs whenever their GitHub branch moves. No Docker, no CI runner, no inbound webhook. A systemd timer polls git, builds into release dirs, swaps a symlink, restarts units one at a time with health checks, and rolls back automatically. Runs as non-root.

## How it works

A per-project systemd timer polls the branch. When the branch tip changes, it builds the new commit into its own release directory and switches a symlink to it. It then restarts the app's systemd units one at a time, checking health after each. If a health check fails, it rolls back automatically and marks that commit as rejected. One script serves every project; each project has its own config file. The script never runs as root.

**Status:** in development, not ready for production. Built and tested so far:
- conf and permission checks, locking;
- fetch and deploy decision;
- build into release dirs;
- switch, rolling restart with health checks, automatic rollback, commit and prune;
- crash recovery: an interrupted deploy is rolled back, finished or held on the next run;
- operator commands (`--hold`, `--resume`, `--rollback`, `--status`) and webhook alerts;
- optional MySQL dump-import hook for staging, with `--import-db` and `--db-baseline`;
- `install.sh` (tool, pinned Node, per-project users, dirs, key and conf), the systemd units and example confs.

Still to come: the operator guide.

## Documentation

- [docs/PLAN.md](docs/PLAN.md): the spec and design decisions (source of truth)
- [docs/INTERNALS.md](docs/INTERNALS.md): how `deploy.sh` works (state files, journal, recovery, process model)
- [docs/SETUP.md](docs/SETUP.md): installing the tool, adding a project, running the tests

## License

[MIT](LICENSE)
