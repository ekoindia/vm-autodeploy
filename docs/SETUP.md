# vm-autodeploy setup

How the tool is installed on a VM and how a project is added, plus how to run the test suite. Names are placeholders (`my-api`, ports 3001+). Real hostnames and confs belong in your private runbook, never in this repo.

> **Status:** not ready for production. Don't install on a real VM before the staging-VM integration gate ([STAGING.md](STAGING.md)) has passed.

## 1. Prerequisites (Ubuntu 24.04+)

Stock packages only: bash 5, git ≥ 2.40, openssh-client, curl, util-linux (`flock`, `setsid`), coreutils (`timeout` and friends), procps (`pgrep`, `ps`), `logger`, tar, gzip, sed, sudo, systemd ≥ 250.

Each project also needs:
- Node from `/opt/node/<ver>`, installed by `install.sh node` (§2);
- a reverse proxy such as nginx (not managed by this tool);
- the `mysql` / `mysqldump` clients, only if the project uses the DB dump hook.

## 2. Install the tool (root, once per VM)

From a checkout of this repo (its parent dirs should be root-owned):

```bash
sudo ./install.sh tool              # rerun after `git pull` to upgrade
sudo ./install.sh node v22.23.5     # any version pinned in node-versions.sha256 (latest v22, v24, v26)
```

`install.sh tool` creates or refreshes:

```
/opt/vm-autodeploy/deploy.sh                  root:root 755
/opt/vm-autodeploy/vm-autodeploy              root:root 755   operator CLI (README, "The vm-autodeploy command")
/usr/local/bin/vm-autodeploy                  symlink → /opt/vm-autodeploy/vm-autodeploy
/opt/vm-autodeploy/hooks/                     root:root 755 (optional helpers)
/opt/vm-autodeploy/node-versions.sha256       root:root 644   pinned Node tarball checksums
/etc/vm-autodeploy/known_hosts                root:root 644   pinned GitHub SSH host keys
/etc/vm-autodeploy/keys/                      root:root 755
/etc/systemd/system/vm-autodeploy@.service    User=deploy-%i, Type=oneshot, TimeoutStartSec=60min,
                                              KillMode=control-group, ExecStart=/opt/vm-autodeploy/deploy.sh %i --tick
/etc/systemd/system/vm-autodeploy@.timer      OnCalendar=minutely, Persistent=false
```

It refuses (exit 1, nothing created) if a parent of these dirs is a symlink, isn't root-owned, or is group/world-writable, or if `/usr/local/bin/vm-autodeploy` exists and isn't a link to `/opt/vm-autodeploy/vm-autodeploy` (remove it and rerun). `deploy.sh` applies the same rule to its conf at every run.

`install.sh node <ver>` needs `tool` first: it reads the installed pins, downloads the official tarball from nodejs.org over HTTPS, checks its sha256 and unpacks it to `/opt/node/<ver>`. An unpinned version is refused without downloading; add its line from `https://nodejs.org/dist/<ver>/SHASUMS256.txt` to `node-versions.sha256` and rerun `tool`. The SHASUMS file's GPG signature isn't checked (gpg isn't a stock dependency).

## 2a. Where things live

### Install locations

| Path | What | Owner, created by |
|---|---|---|
| `/opt/vm-autodeploy/` | `deploy.sh`, the `vm-autodeploy` CLI, `hooks/`, `node-versions.sha256` | root, `install.sh tool` |
| `/usr/local/bin/vm-autodeploy` | symlink to the CLI | root, `install.sh tool` |
| `/opt/node/<ver>/` | pinned Node runtimes | root, `install.sh node` |
| `/etc/vm-autodeploy/known_hosts` | pinned GitHub SSH host keys | root, `install.sh tool` |
| `/etc/vm-autodeploy/<p>.conf` | project conf | `root:deploy-<p>` 640, `install.sh project` (then edited by hand) |
| `/etc/vm-autodeploy/keys/<p>` | read-only GitHub deploy key | `deploy-<p>` 600, `install.sh project` |
| `/etc/systemd/system/vm-autodeploy@.{service,timer}` | the poll units | root, `install.sh tool` |
| `/etc/systemd/system/vm-autodeploy@<p>.service.d/app-root.conf` | `RequiresMountsFor=<APP_ROOT>`: ticks wait for the app root's mount | root 644, `install.sh project` |
| `/etc/sudoers.d/vm-autodeploy-<p>` | `systemctl restart` whitelist | root, by hand with `visudo -f` (§3 step 3) |
| `APP_ROOT` (e.g. `/data/my-api`) | `repo.git`, `releases/`, `current`, `shared/`, `state/`, `home/` | `deploy-<p>`, `install.sh project` |
| `LIVE_LINK` (e.g. `/srv/apps/my-api`) | static symlink → `APP_ROOT/current`; units use it | root, by hand (§3 step 4) |

### Why `/opt` and `/etc`

- **Convention.** `/opt` is for add-on software, `/etc` for host config. Operators look there first, and config backups of `/etc` usually pick up the confs.
- **Trust checks.** `install.sh tool` refuses when a parent of these dirs is a symlink, not root-owned, or group/world-writable, and `deploy.sh` checks the conf path the same way on every run. `/opt` and `/etc` on a stock Ubuntu pass.
- **Usually on the root filesystem.** They're there at boot, before any separately mounted data disk.
- **Fixed paths.** The service's `ExecStart`, the CLI (`DEPLOY_SH`), `install.sh` (`OPT_DIR`, `ETC_DIR`), the docs and the example confs (`NODE_BIN`, hook `source` lines) all name `/opt/...` and `/etc/...`. Moving the tool would be a spec change (PLAN §4, §5).
- **Small.** The tool is a few scripts; it doesn't need the data disk's space.

### Is `/data` ok?

- **For the tool and its confs: no.** For the reasons above, keep them in `/opt` and `/etc`.
- **For a project's `APP_ROOT`: yes.** That's where the disk space goes (releases, `repo.git`, `shared/`, DB backups). Use `sudo ./install.sh project my-api --app-root /data/my-api`. It creates the layout; changing `APP_ROOT` in a conf by hand doesn't. Requirements:
  - `/data` (every parent of `APP_ROOT`) must be root-owned, not group/world-writable, and not a symlink, or `install.sh project` refuses.
  - If `/data` is a separate mount, check it's mounted (`findmnt /data`) before running `install.sh project`. Otherwise the project is created on the root filesystem and hidden once `/data` mounts. `install.sh project` also writes `RequiresMountsFor=/data/my-api` into a drop-in for `vm-autodeploy@my-api.service`, so ticks wait for the mount instead of running on the bare mount point. It writes it for every project, because a no-op on the root filesystem is safer than guessing whether the mount is there. Manual runs (`deploy.sh` by hand, `vm-autodeploy run`) don't go through the unit and don't wait.
  - Use a new dir for a new project. Run on an existing dir, `install.sh project` takes it over: it sets mode 755, chowns it to `deploy-my-api` and may change or refuse its subdirs. Move an old manual checkout out of `/data/my-api` first. Rerunning `install.sh project` on its own app root is fine.

### Why one deploy user per project

Not one shared deploy user for all apps. A deploy runs the project's build, which runs third-party code (`npm ci` install scripts, build tools). With a shared user, one app's build could rewrite another app's releases and state, read every project's deploy key and conf, and restart every project's units through the combined sudoers rules. One user per project limits that damage to the project itself.

Per-project users cost nothing to run. `install.sh project` creates them as system users with `nologin` and no password (existing users are checked, not modified), and nobody logs in as them. Humans use `sudo -u deploy-<p>` or the `vm-autodeploy` CLI. `install.sh project` refuses a `deploy-<p>` and `svc-<p>` that share a uid, and the CLI refuses to run a project whose deploy user shares a uid with another configured project's deploy user.

## 3. Add a project (root, once per project)

The example uses project `my-api`, app root `/data/my-api`, and two instances `my-api@1.service` / `my-api@2.service` on ports 3001 and 3002.

```bash
sudo ./install.sh project my-api --app-root /data/my-api
```

Project names: `[a-z0-9-]`, at most 25 chars. App root: an absolute path of `[A-Za-z0-9._-]` components. It creates (rerunning is safe):

| What | Owner, mode |
|---|---|
| users `deploy-my-api` (runs `deploy.sh`, home `APP_ROOT/home`) and `svc-my-api` (runs the app); system users, `nologin` | existing users are checked, never modified |
| `/data/my-api` (`APP_ROOT`) | `deploy-my-api`, 755 (deploy.sh swaps `current` here) |
| `APP_ROOT/releases/` | `deploy-my-api`, 755 (`repo.git` is created by the first deploy) |
| `APP_ROOT/state/` | `deploy-my-api`, 750 (deploy.sh enforces 750) |
| `APP_ROOT/home/` | `deploy-my-api`, 700 (npm cache, `~/.ssh`) |
| `APP_ROOT/shared/` | root, 755 |
| `APP_ROOT/shared/db-backups/` | `deploy-my-api`, 700 (DB hook backups). Created only while the app root is still root-owned; a later run verifies it and, if it's missing, stops and prints the `install -d` command |
| `/etc/vm-autodeploy/keys/my-api` (+ `.pub`) | `deploy-my-api`, 600: ed25519 deploy key, created once; the public key is printed |
| `/etc/vm-autodeploy/my-api.conf` | `root:deploy-my-api`, 640: copy of `examples/single-build.conf` with `APP_ROOT` set, created once. Until you edit it, `vm-autodeploy status` says `conf error: REPO must be …` (the `<org>` placeholder) |
| `/etc/systemd/system/vm-autodeploy@my-api.service.d/app-root.conf` | root, 644: `RequiresMountsFor=<app root>`, rewritten on every run (then `systemctl daemon-reload`) |

It refuses (exit 1, before changing anything) when the app root's parent isn't trusted, the app root or one of its subdirs is a symlink, or an existing `deploy-my-api` / `svc-my-api` has uid 0, shares a uid with the other, or has a different home (another app root). Once the app root belongs to the deploy user, an existing subdir with the wrong owner or mode is not fixed: the run stops and prints the exact `chown`/`chmod` to apply.

Then, by hand (each needs a decision `install.sh` can't make; it prints these steps):

1. **Deploy key.** Add the printed public key to the GitHub repo as a **read-only** deploy key.
2. **Conf.** Edit `/etc/vm-autodeploy/my-api.conf`. Other starting points are in `examples/`.
   - Bash, sourced. Required keys: `REPO BRANCH APP_ROOT SERVICES NODE_BIN`. The full key list and validation rules are in PLAN §6.
   - Any file the conf `source`s must follow the same rules: root-owned, not group/world-writable, no symlink anywhere in its path.
   - Health URLs and REPO must never contain credentials or tokens.
3. **Sudoers.** Install `/etc/sudoers.d/vm-autodeploy-my-api` via `visudo -f`, with exact arguments and no wildcards:
   ```
   deploy-my-api ALL=(root) NOPASSWD: /usr/bin/systemctl restart my-api@1.service, /usr/bin/systemctl restart my-api@2.service
   ```
   deploy.sh runs exactly `sudo -n systemctl restart <unit>`, with no `--`, so it matches this line.
4. **LIVE_LINK.** `ln -s /data/my-api/current /srv/apps/my-api` (root-owned). Units use this path, so they never change.
5. **Shared paths.** Every path in `SHARED_PATHS(_PRE)` must exist under `APP_ROOT/shared/` before the first deploy, because deploy.sh doesn't create them. Runtime-writable paths (logs, sqlite): `svc-my-api`; config files: `root:svc-my-api` 640.
6. **App units.** Start from `systemd/examples/`:
   - they run as `svc-my-api` with `Restart=on-failure` and `WorkingDirectory=/srv/apps/my-api[/subdir]`;
   - ports must be above 1024;
   - each needs a health URL that returns 2xx when ready (or use `any`).
7. **First run by hand, then enable the timer:**
   ```
   sudo -u deploy-my-api /opt/vm-autodeploy/deploy.sh my-api --deploy
   systemctl enable --now vm-autodeploy@my-api.timer
   ```

### Optional: the MySQL dump hook (staging only)

For staging databases rebuilt from SQL dumps kept in the repo (PLAN §9). Not for production: the import runs while the old instances still serve traffic.

1. Install the `mysql` / `mysqldump` clients.
2. Create the client options file, e.g. `/etc/vm-autodeploy/my-api.my.cnf`, owned `root:deploy-my-api`, mode 640:
   ```
   [client]
   user=<db user>
   password=<db password>
   host=127.0.0.1
   [mysql]
   database=<schema>   # only if the dumps don't select their schema themselves (USE / --databases)
   ```
   Keep `database=` out of `[client]`: mysqldump reads that group too and rejects it.
3. Add to the conf:
   ```bash
   source /opt/vm-autodeploy/hooks/mysql-dump-import.sh
   DB_DUMP_DIR=db/dumps
   DB_DUMP_FILES="db/dumps/schema.sql db/dumps/seed.sql"   # imported in this order, all under DB_DUMP_DIR
   DB_BACKUP_SCHEMAS="my_api"
   DB_CNF=/etc/vm-autodeploy/my-api.my.cnf
   # DB_SED='s/utf8mb4_0900_ai_ci/utf8mb4_general_ci/g'    # optional rewrite before import
   post_switch(){ mysql_dump_import; }
   ```
   deploy.sh refuses the conf if a DB key is missing or `DB_CNF` doesn't exist.
4. Check the backup dir: `install.sh project` creates `APP_ROOT/shared/db-backups` (`deploy-my-api`, 700). `shared/` is root-owned, so the hook can't create it itself. A project added before install.sh did this: disable the timer, wait until no deploy is running, rerun `sudo ./install.sh project my-api --app-root …`, and run the `install -d` command it prints.
   The DB user needs privileges on its schemas only (the backup runs with `--no-tablespaces`, so no global `PROCESS`).
5. Tell the hook what the DB currently holds, or every deploy skips the import with "baseline unknown":
   - the DB already matches a commit: `deploy.sh my-api --db-baseline <sha>` (the commit must have been fetched, so deploy once first);
   - otherwise import now: `deploy.sh my-api --import-db`, then `--resume` (see the [README](../README.md#database-staging-hook)).

Backups go to `APP_ROOT/shared/db-backups/` (700, files 600, last 3 kept); a backup is refused when free space is under twice the previous one. `--single-transaction` gives a consistent backup only for InnoDB tables; MyISAM tables may be backed up mid-change.

### Removing a unit from `SERVICES` later

Stop and disable the unit first, then delete `APP_ROOT/state/unit.<unit>`. Otherwise its state file keeps protecting old releases, and after 8 more deploys, deploys hold with "too many unresolved releases" (INTERNALS §6).

## 4. Day-to-day

Operating a project (status, logs, alerts, deploy, hold and resume, rollback, DB recovery, removing a project) is in the [README](../README.md), the operator guide. Day to day, `sudo vm-autodeploy list` shows every project at once, and `sudo vm-autodeploy logs <p> -f` follows one.

## 5. Running the tests

The suite needs Linux: bash ≥ 5, GNU coreutils, util-linux `flock` and `setsid`, procps, git, and shellcheck for linting. On a stock Ubuntu 24.04 box only shellcheck is missing (`apt install shellcheck`). The suite refuses to run as root.

```bash
bash test/test.sh                  # all cases (~5 min)
bash test/test.sh first_deploy_ok  # one case (function name without t_)
shellcheck -x deploy.sh install.sh vm-autodeploy hooks/mysql-dump-import.sh test/test.sh test/stubs/_lib.sh test/stubs/{sudo,systemctl,curl,mysql,mysqldump,npm,logger,id,ssh,useradd,getent,chown,stat,journalctl}
```

Exit codes: 0 all passed, 1 any failure, 77 prerequisites missing.

The checkout's parent directories must pass the same trust rule as a conf: no symlinks, owned by root or you, not group/world-writable. The harness checks this and names any offending path.

A failing case keeps its directory under `test/tmp/` for inspection; passing cases clean up. Every system command the tool touches is stubbed, so the suite never restarts real services, creates users, changes ownership or calls the network. install.sh runs as fake root (the `id` stub) against a fake root dir under the case dir.
