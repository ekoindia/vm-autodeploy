# vm-autodeploy setup

How the tool is installed on a VM and how a project is added, plus how to run the test suite. Names are placeholders (`my-api`, ports 3001+). Real hostnames and confs belong in your private runbook, never in this repo.

> **Status:** `install.sh` and the systemd unit files arrive in phase i, and these steps will then shrink to `install.sh tool` / `install.sh project …`. Until then, this is the manual procedure `install.sh` will automate. Don't install on a real VM before the staging-VM integration gate (PLAN §12) has passed.

## 1. Prerequisites (Ubuntu 24.04+)

Stock packages only: bash 5, git ≥ 2.40, openssh-client, curl, util-linux (`flock`, `setsid`), coreutils (`timeout` and friends), procps (`pgrep`, `ps`), `logger`, tar, gzip, sed, sudo, systemd ≥ 250.

Each project also needs:
- Node from `/opt/node/<ver>`: the official tarball, checksum-pinned in `node-versions.sha256` (phase i);
- a reverse proxy such as nginx (not managed by this tool);
- the `mysql` / `mysqldump` clients, only if the project uses the DB dump hook.

## 2. Install the tool (root, once per VM)

```
/opt/vm-autodeploy/deploy.sh                  root:root 755
/opt/vm-autodeploy/hooks/                     root:root 755 (optional helpers)
/etc/vm-autodeploy/                           root:root 755
/etc/vm-autodeploy/known_hosts                root:root 644   pinned GitHub SSH host keys
/etc/systemd/system/vm-autodeploy@.service    User=deploy-%i, Type=oneshot, TimeoutStartSec=60min,
                                              KillMode=control-group, ExecStart=/opt/vm-autodeploy/deploy.sh %i --tick
/etc/systemd/system/vm-autodeploy@.timer      OnCalendar=minutely, Persistent=false
```

`deploy.sh` and every parent directory of the confs must be root-owned and not group- or world-writable. The script refuses to run otherwise.

## 3. Add a project (root, once per project)

The example uses project `my-api`, app root `/srv/vm-autodeploy/my-api`, and two instances `my-api@1.service` / `my-api@2.service` on ports 3001 and 3002.

1. **Users.**
   - `deploy-my-api` is a system user with `nologin`. It runs `deploy.sh`.
   - `svc-my-api` is a system user that runs the app.
2. **Directories:**

   | Path | Owner, mode |
   |---|---|
   | `/srv/vm-autodeploy/my-api` (`APP_ROOT`) | `deploy-my-api`, 755 (deploy.sh swaps `current` here) |
   | `APP_ROOT/repo.git`, `releases/` | `deploy-my-api`, 755 (created by deploy.sh if missing) |
   | `APP_ROOT/state/` | `deploy-my-api`, 750 (deploy.sh enforces 750) |
   | `APP_ROOT/shared/` | root, 755 |
   | `APP_ROOT/shared/<path>` | runtime-writable paths (logs, sqlite) `svc-my-api`; config files `root:svc-my-api` 640. Every path listed in `SHARED_PATHS(_PRE)` must exist here before the first deploy, because deploy.sh doesn't create them |
   | `/srv/apps/my-api` (`LIVE_LINK`) | root-owned symlink → `APP_ROOT/current`; units use this path, so they never change |

3. **Deploy key.**
   - Generate a key at `/etc/vm-autodeploy/keys/my-api`, owned by `deploy-my-api`, mode 600.
   - Add its public half to the GitHub repo as a **read-only** deploy key.
4. **Conf.**
   - Create `/etc/vm-autodeploy/my-api.conf`, owned `root:deploy-my-api`, mode 640. Start from `examples/` (phase i).
   - Bash, sourced. Required keys: `REPO BRANCH APP_ROOT SERVICES NODE_BIN`. The full key list and validation rules are in PLAN §6.
   - Any file the conf `source`s must follow the same rules: root-owned, not group/world-writable, no symlink anywhere in its path.
   - Health URLs and REPO must never contain credentials or tokens.
5. **Sudoers.** Install `/etc/sudoers.d/vm-autodeploy-my-api` via `visudo`, with exact arguments and no wildcards:
   ```
   deploy-my-api ALL=(root) NOPASSWD: /usr/bin/systemctl restart my-api@1.service, /usr/bin/systemctl restart my-api@2.service
   ```
   deploy.sh runs exactly `sudo -n systemctl restart <unit>`, with no `--`, so it matches this line.
6. **App units:**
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
4. Tell the hook what the DB currently holds, or every deploy skips the import with "baseline unknown":
   - the DB already matches a commit: `deploy.sh my-api --db-baseline <sha>` (the commit must have been fetched, so deploy once first);
   - otherwise import now: `deploy.sh my-api --import-db`, then `--resume` (see §4).

Backups go to `APP_ROOT/shared/db-backups/` (700, files 600, last 3 kept); a backup is refused when free space is under twice the previous one. `--single-transaction` gives a consistent backup only for InnoDB tables; MyISAM tables may be backed up mid-change.

### Removing a unit from `SERVICES` later

Stop and disable the unit first, then delete `APP_ROOT/state/unit.<unit>`. Otherwise its state file keeps protecting old releases, and after 8 more deploys, deploys hold with "too many unresolved releases" (INTERNALS §6).

## 4. Day-to-day (until the README operator guide lands in phase j)

- **Logs:** `journalctl -u vm-autodeploy@my-api` (runs), or `journalctl -t vm-autodeploy` (alerts).
- **Deploy now:** `sudo -u deploy-my-api /opt/vm-autodeploy/deploy.sh my-api --deploy`.
- **Rebuild the same commit:** use `--force` instead of `--deploy`. It always produces a new release id.
- **Status:** `deploy.sh my-api --status` (read-only, no lock): hold reason, journal, live link, deployed/last_good/previous/rejected, last poll and every unit pin, flagged `stale` or `unresolved`.
- **Pause / un-pause:** `--hold "reason"` / `--resume`. A hold blocks `--tick`, `--deploy` and `--force` and re-alerts CRIT hourly.
- **Roll back:** `--rollback` (to `previous`) or `--rollback <id>`. It holds first, makes that release live on every unit, records it as deployed and rejects the commit rolled back from. Run `--resume` once a fix has landed.
- **Held deploy:** `--resume` refuses while `current` isn't the deployed release or a unit pin is unresolved. Make one release live first: `--rollback <deployed id>` to go back, or `--rollback <held id>` to keep the new one. A held *first* deploy whose release is broken: stop the units, delete `APP_ROOT/current` and `state/unit.*`, then `--resume`.
- **DB hook:** an import failure (or a crash during one) holds the deploy with the link on the new release and no restarts, because the DB state is unknown. Fix the cause or restore the DB from `shared/db-backups/` (`gunzip -c <file> | mysql --defaults-extra-file=<DB_CNF>`), then either:
  - `--import-db` (imports the release `current` points at), then `--rollback <that id>` to restart the units onto it, then `--resume`; or
  - after a manual restore to an older state, `--db-baseline <sha of that state>`, then `--rollback <deployed id>` and `--resume`. That rollback rejects the held commit: push a fix or use `--force` to retry it.

  `--import-db` always leaves the project held, even on success: check the app, then `--resume`.
- **Webhook alerts:** set `ALERT_WEBHOOK_FILE` in the conf to a file holding exactly one `https://…` incoming-webhook URL and a final newline, owned by `deploy-my-api` mode 600 (or `root:deploy-my-api` 640), and not a symlink. Never put the URL in the conf itself.
- **After a crash, reboot or killed run:** nothing to do by hand. The next run (timer or manual) reads `state/journal` and recovers first, even if the project is disabled or inside its poll interval: an interrupted build is cleaned up, an interrupted switch or restart is rolled back, an interrupted commit is finished, and anything after `post_switch` is held. A deploy rolled back this way marks its commit rejected; push a new commit or run `--force` to retry it. "corrupt state" means the journal disagrees with the files, and a human must look.
- **Exit codes:** 0 ok, skipped, or busy tick; 1 failure or refusal; 64 usage; 75 busy (manual).

## 5. Running the tests

The suite needs Linux: bash ≥ 5, GNU coreutils, util-linux `flock` and `setsid`, procps, git, and shellcheck for linting. On a stock Ubuntu 24.04 box only shellcheck is missing (`apt install shellcheck`). The suite refuses to run as root.

```bash
bash test/test.sh                  # all cases (~5 min)
bash test/test.sh first_deploy_ok  # one case (function name without t_)
shellcheck -x deploy.sh hooks/mysql-dump-import.sh test/test.sh test/stubs/_lib.sh test/stubs/{sudo,systemctl,curl,mysql,mysqldump,npm,logger,id,ssh}
```

Exit codes: 0 all passed, 1 any failure, 77 prerequisites missing.

The checkout's parent directories must pass the same trust rule as a conf: no symlinks, owned by root or you, not group/world-writable. The harness checks this and names any offending path.

A failing case keeps its directory under `test/tmp/` for inspection; passing cases clean up. Every system command the tool touches is stubbed, so the suite never restarts real services or calls the network.
