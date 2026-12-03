# vm-autodeploy

Auto-deploy apps on shared Linux VMs whenever their GitHub branch moves. No Docker, no CI runner, no inbound webhook. A systemd timer polls git, builds into release dirs, swaps a symlink, restarts units one at a time with health checks, and rolls back automatically. Runs as non-root.

## How it works

A per-project systemd timer polls the branch. When the branch tip changes, it builds the new commit into its own release directory and switches a symlink to it. It then restarts the app's systemd units one at a time, checking health after each. If a health check fails, it rolls back automatically and marks that commit as rejected. One script serves every project; each project has its own config file. The script never runs as root.

**Status:** feature-complete and covered by the test suite, but **not yet for production**: first pass the staging-VM integration gate ([docs/STAGING.md](docs/STAGING.md)) with a throwaway project, real units and a real nginx upstream.

This README is the operator guide. Installing and adding a project in full detail: [docs/SETUP.md](docs/SETUP.md). The examples use project `my-api`, app root `/data/my-api`, units `my-api@1.service` and `my-api@2.service`. Where the tool, confs and app roots live, and why (including whether `/data` works and why each project gets its own deploy user): [SETUP §2a](docs/SETUP.md#2a-where-things-live).

**Running commands.** There are two ways:
- **`sudo vm-autodeploy <command>`**, the operator command ([below](#the-vm-autodeploy-command)). It lists projects, runs any project or all of them, and shows logs. It runs as root but only dispatches: it runs `deploy.sh` as each project's deploy user and reads journald, and never reads a conf or a project's state itself.
- **`deploy.sh`** directly. It refuses to run as root; it runs as the project's deploy user. Throughout this guide, `deploy.sh my-api <mode>` means:

  ```bash
  sudo -u deploy-my-api /opt/vm-autodeploy/deploy.sh my-api <mode>
  ```

Every `deploy.sh my-api --<mode>` below has a `sudo vm-autodeploy <mode> my-api` equivalent. Editing confs, `install.sh` and `systemctl` need root.

## The `vm-autodeploy` command

Installed by `install.sh tool` as `/usr/local/bin/vm-autodeploy`. `vm-autodeploy` alone prints its help.

| Task | Command |
|---|---|
| Every project: timer, enabled, held, live release, last result and when | `sudo vm-autodeploy list` |
| One project's full state | `sudo vm-autodeploy status my-api` |
| Deploy now if the branch moved | `sudo vm-autodeploy deploy my-api`, or every project: `sudo vm-autodeploy deploy --all` |
| Deploy if the branch moved, else restart the live release | `sudo vm-autodeploy redeploy my-api`, or `sudo vm-autodeploy redeploy --all` |
| Rebuild and redeploy the same commit | `sudo vm-autodeploy force my-api` |
| Roll back | `sudo vm-autodeploy rollback my-api [id]` |
| Pause / un-pause | `sudo vm-autodeploy hold my-api "reason"` / `sudo vm-autodeploy resume my-api` |
| DB hook | `sudo vm-autodeploy import-db my-api`, `sudo vm-autodeploy db-baseline my-api <sha>` |
| Logs of timer **and** manual runs | `sudo vm-autodeploy logs my-api [-f] [-n N] [--since TIME]` (default: last 200 lines) |

```
$ sudo vm-autodeploy list
PROJECT                  TIMER    ENABLED HELD LIVE                               LAST-RESULT    WHEN
my-api                   active   yes     no   89abcdef0123-20261202T091000-c3d4  deployed       2026-12-02 09:10Z
my-worker                inactive no      yes  0123456789ab-20261201T101500-a1b2  restart-failed 2026-12-01 10:20Z
```

- **Projects** are the `/etc/vm-autodeploy/<name>.conf` files. `list` reads each project's `deploy.sh --summary` (without the lock, so a row can be mid-deploy inconsistent). `LAST-RESULT` is the last recorded deployment outcome ([`last_result`](#reading---status)); `WHEN` is in UTC. A row reads `error (deploy user)`, `error (rc N)` or `error (bad summary)` when that project couldn't be read; `list` then exits 1.
- **No duplicate runs:** every run of a project, timer or manual, takes the project's lock. A manual run that finds it held waits 5 s, then gives up with exit 75 ("busy"); a timer run that finds it held exits 0 and the next tick retries.
- **`--all`** runs the projects one after another, prints `== <name> ==` before each and a result line per project at the end (`ok`, `busy`, `failed (rc N)`). A busy or failing project doesn't stop the others. Exit 1 if any failed, else 75 if any was busy, else 0. `ENABLED=no` only stops the timer, so `--all` includes those projects; held projects report `held` and do nothing.
- **Logs:** manual runs print to the terminal and also go to journald with the tag `vm-autodeploy@<name>`; timer runs log under the unit `vm-autodeploy@<name>.service`. `logs` shows both, and accepts only `-f`, `-n` (1–100000) and `--since`. The tag is a convenience, not an audit trail: any local process can log under it.
- **Who may run it:** root, or whoever a sudoers grant lets run it. It can deploy every project and read every project's logs. It refuses a project whose deploy user is missing, has uid 0 or shares its uid with another project's deploy user. It sets its own `PATH`.

## Quick reference

| Task | Command |
|---|---|
| What is live, is it held? | `deploy.sh my-api --status` |
| Same, one machine-readable line | `deploy.sh my-api --summary` |
| All modes, briefly | `deploy.sh --help` |
| Logs of the runs | `journalctl -u vm-autodeploy@my-api` |
| Alerts only | `journalctl -t vm-autodeploy` |
| Deploy now (if the branch moved) | `deploy.sh my-api --deploy` |
| Deploy if the branch moved, else restart the live release | `deploy.sh my-api --redeploy` |
| Rebuild and redeploy the same commit | `deploy.sh my-api --force` |
| Pause deploys / un-pause | `deploy.sh my-api --hold "reason"` / `deploy.sh my-api --resume` |
| Roll back | `deploy.sh my-api --rollback` (to the previous release) or `deploy.sh my-api --rollback <id>` |
| Re-import the DB dumps (staging hook) | `deploy.sh my-api --import-db` |
| Tell the hook what the DB holds | `deploy.sh my-api --db-baseline <sha>` |
| What the timer runs every minute | `deploy.sh my-api --tick` (returns at once until `POLL_INTERVAL` has passed) |
| Stop polling | `ENABLED=no` in the conf, or `systemctl disable --now vm-autodeploy@my-api.timer` |
| Upgrade the tool | `git pull` in the checkout, then `sudo ./install.sh tool` |
| Install another Node | `sudo ./install.sh node v24.23.0` |
| Add a project | `sudo ./install.sh project my-api --app-root /data/my-api` ([below](#adding-a-project)) |

Release ids look like `89abcdef0123-20261202T091000-c3d4`: the commit's first 12 hex chars, the UTC build time, a random suffix. They are the directory names under `releases/`.

## Reading `--status`

`--status` takes no lock and changes nothing, so it is safe at any time, even mid-deploy (rerun it if the fields look inconsistent).

```
my-api (read without the lock; fields can be mid-deploy inconsistent)
enabled: yes
held: no
journal: op=deploy phase=done old=0123456789ab-20261201T101500-a1b2 new=89abcdef0123-20261202T091000-c3d4 unit=- hook=no ts=1764666610
current: 89abcdef0123-20261202T091000-c3d4
deployed: 89abcdef0123-20261202T091000-c3d4 (89abcdef0123)
last_good: 89abcdef0123-20261202T091000-c3d4
previous: 0123456789ab-20261201T101500-a1b2
rejected: -
db_imported: -
last_poll: 1764666700 (42s ago)
last_result: 1764666610 deployed 89abcdef0123-20261202T091000-c3d4 (132s ago)
unit my-api@1.service: 89abcdef0123-20261202T091000-c3d4
unit my-api@2.service: 89abcdef0123-20261202T091000-c3d4
```

Healthy means: `held: no`, the journal at `phase=done`, `current` equal to `deployed`, and every unit line showing that same single id.

| Field | Meaning |
|---|---|
| `enabled` | the conf's `ENABLED` (`no`: the timer does nothing; manual modes still work) |
| `held` | `no`, or the HOLD reason. While held, nothing deploys ([When a project is held](#when-a-project-is-held)) |
| `journal` | the last deploy or rollback record; anything but `phase=done` means a run is in progress or was interrupted |
| `current` | the release the `current` symlink points at (what restarted units load) |
| `deployed` | the release last committed as deployed, with its commit |
| `last_good` / `previous` | the last release that passed every health check / the one before the current deploy (default `--rollback` target) |
| `rejected` | a commit that failed and won't be retried until a new commit lands or you `--force` |
| `db_imported` | the commit whose dumps the DB hook last imported |
| `last_poll` | when the last fetch ended |
| `last_result` | the last recorded deployment outcome: `<epoch> <result> <release id or sha12>`, result one of `deployed`, `restarted`, `restart-failed`, `build-failed`, `refused`, `rolled-back`, `held`, `manual-rollback`. Fetch failures and skips aren't recorded (see `last_poll`) |
| `unit <u>` | the release(s) that unit may be running; `(unresolved: N candidates)` means a restart's outcome is unknown, `(stale: not in SERVICES)` means the unit was removed from the conf |

A value of `-` means absent; `invalid` or `unreadable` means a damaged state file. `not initialized` means the project never ran.

## Logs and alerts

- `sudo vm-autodeploy logs my-api`: timer runs and manual runs made with `vm-autodeploy` (add `-f` to follow).
- `journalctl -u vm-autodeploy@my-api`: every timer run. Each run logs a `decide:` line (`decide: deploy <sha12> (new commit)` or `decide: skip (up to date at <sha12>)`), and build or hook output, masked for common secret patterns.
- `journalctl -t vm-autodeploy`: alerts only, from every project.
- **Webhook:** set `ALERT_WEBHOOK_FILE` in the conf to a file holding exactly one `https://…` incoming-webhook URL and a final newline, owned by `deploy-my-api` mode 600 (or `root:deploy-my-api` 640), not a symlink. Never put the URL in the conf itself. Alerts arrive as `[LEVEL] <host> my-api: <message>`.

Fetch and build WARNs are sent at most once an hour (the run still retries every poll). A HOLD re-sends its CRIT at most hourly until resolved.

| Level | Message | What to do |
|---|---|---|
| INFO | `deployed <id> (<sha12>)` | nothing |
| INFO | `held by operator: <reason>` | nothing; `--resume` when ready |
| INFO | `restarted <id> (nothing new to deploy)` | nothing (`--redeploy` restarted the live release) |
| INFO | `DB imported from <id> (<sha12>); held until --resume` | check the app, then `--resume` ([Database](#database-staging-hook)) |
| WARN | `fetch failed (rc <n>)` | check network, deploy key and `REPO`; retried every poll |
| WARN | `build of <sha12> failed: <reason>` | read the run log; live is untouched and the commit is retried every poll, so push a fix |
| WARN | `rolled back <sha12> (<id>) to <id>: <why>` | the new release failed health; the old one is live again and the commit is rejected. Push a fix (or `--force` to retry) |
| WARN | `manual rollback to <id> done; held until --resume` | `--resume` once a fix has landed |
| CRIT | `held: <reason>` | see [When a project is held](#when-a-project-is-held) |
| CRIT | `restart of <id> failed: <why>` | a `--redeploy` restart failed; the units after it weren't touched, and the project is **not** held. Fix the app or unit, then `--redeploy` again (or push a fix) |
| CRIT | `refusing <sha12>: <what> (git archive can't carry submodules or LFS); marked rejected` | remove the submodule or LFS use from the repo, push a new commit |
| CRIT | `import-db of <id> failed, DB state unknown; held until --resume` | [Database](#database-staging-hook) |

## Everyday tasks

- **Deploy now:** `deploy.sh my-api --deploy`. Deploys only if the branch tip changed and isn't rejected; ignores `ENABLED` and `POLL_INTERVAL`, but not a HOLD.
- **Redeploy:** `deploy.sh my-api --redeploy`. Fetches; if there's something `--deploy` would deploy, deploys it. Otherwise (up to date, tip rejected, or changes only outside `WATCH_PATHS`) restarts every unit onto the live release with health checks, without rebuilding. Needs one release consistently live (as `--resume` does). A failed restart sends CRIT `restart of <id> failed`, stops before the remaining units and does **not** hold the project.
- **Rebuild the same commit** (e.g. after changing `NODE_BIN` or a shared config file): `deploy.sh my-api --force`. Always builds a new release id; also retries a rejected commit.
- **Pause / un-pause:** `deploy.sh my-api --hold "db migration"` blocks `--tick`, `--deploy` and `--force`; `deploy.sh my-api --resume` lifts it. `--resume` refuses while the live state is mixed ([below](#when-a-project-is-held)).
- **Stop polling:** set `ENABLED=no` in the conf (manual `--deploy` still works), or `systemctl disable --now vm-autodeploy@my-api.timer`.
- **Change the conf:** edit `/etc/vm-autodeploy/my-api.conf` as root, keeping it `root:deploy-my-api` 640. It is read fresh by every run; a `REPO` change applies at the next fetch. A conf the tool refuses prints `conf error: <what>`.
- **Upgrade the tool:** `git pull` in your checkout, then `sudo ./install.sh tool`. A run already in progress keeps the old script; the next one uses the new one.
- **Use another Node version:** `sudo ./install.sh node <vX.Y.Z>` (must be pinned in `node-versions.sha256`), set `NODE_BIN=/opt/node/<vX.Y.Z>/bin` in the conf and in the app units' `ExecStart`, then `deploy.sh my-api --force`.

## Rolling back

```bash
deploy.sh my-api --rollback                                   # to `previous`
deploy.sh my-api --rollback 0123456789ab-20261201T101500-a1b2 # to any kept release
```

Kept releases are the `KEEP_RELEASES` newest plus `deployed`, `last_good`, `previous` and anything a unit may still run; list them with `ls /data/my-api/releases/`.

A rollback holds the project **first** (so the next tick doesn't redeploy the bad commit), makes the release live on every unit with health checks, records it as deployed, and rejects the commit rolled back from. It stays held: once a fix is pushed, `deploy.sh my-api --resume`, and the next tick deploys the new commit. The database is not rolled back; if the DB hook imported newer dumps, a warning says so.

## When a project is held

A HOLD stops every automatic and manual deploy until a human acts. It is raised when the tool can't safely decide on its own, and the CRIT `held: <reason>` alert (and `--status`) carries the reason. Find it below. Every path ends with `deploy.sh my-api --resume`, which only succeeds once one release is consistently live: `current` equals `deployed` and every unit is on it.

| Cause | Message | What to do |
|---|---|---|
| first deploy failed health or a restart | `first deploy of <id> failed: <why>` | fix the app or conf. To keep the release once it works: `--rollback <id>`, then `--resume`. If it's broken: stop the units, delete `APP_ROOT/current` and `state/unit.*`, then `--resume` |
| run killed during a first deploy | `first deploy of <id> interrupted at <phase>` | same as above |
| automatic rollback failed | `rollback to <id> failed: <why>` | units may run different releases. Pick one that works and `--rollback <that id>`, then `--resume` |
| rollback target damaged | `old release <id> is unusable; <why>` | `--rollback <another id>` (see `ls releases/`), then `--resume` |
| the `post_switch` hook failed | `post_switch failed for <id>; link left on it` | the DB state is unknown; follow [Database](#database-staging-hook) |
| run killed during the hook | `deploy of <id> interrupted at <phase>; DB state unknown, link left on it` | same as above |
| app failed after the hook ran | `deploy of <id> failed after post_switch: <why>` | decide: **forward** with `--rollback <new id>` (restarts onto it), check, `--resume`; or **back**: restore the DB, `--db-baseline <old sha>`, `--rollback <old id>`, check, `--resume` |
| run killed after the hook ran | `deploy of <id> interrupted after post_switch; link left on it` | same as above |
| a unit's restart outcome is unknown too often | `unit <u> has too many unresolved releases; stop or retire it, fix state/unit.<u>, then --resume` | [resolve the unit](#resolving-an-unresolved-unit), then `--resume` |
| same, during a rollback | `unit <u> has too many unresolved releases` | same as above |
| same, unit not named | `unit has too many unresolved releases; resolve state/unit files, then --resume` | same as above, for every `unresolved` unit |
| you rolled back | `manual rollback to <id>` | `--resume` once the fix is pushed |
| you paused it | `held by operator` | `--resume` when ready |
| you ran `--import-db` | `import-db of <id>` | check the app, `--resume` |
| `--import-db` failed | `import-db of <id> failed, DB state unknown` | [Database](#database-staging-hook) |
| `--resume` or `--redeploy` refused: link and deployed differ | `<mode> refused: current is <id> but deployed is <id>; <fix>` | make one release live with `--rollback <id>`, then `--resume` |
| `--resume` or `--redeploy` refused: a unit is unresolved | `<mode> refused: state/unit.<u> is not resolved to <id>; <fix>` | same as above |
| state files disagree (every run exits 1, no HOLD) | `corrupt state: <what>` | a human compares `APP_ROOT/state/` with [INTERNALS](docs/INTERNALS.md) §3–5. Don't edit state files casually |

Reasons of automatic holds are sanitized before they are stored, so in `--status`, the HOLD file and the CRIT alert a `;` shows as `_` (e.g. `post_switch failed for <id>_ link left on it`); commas stay.

### Resolving an unresolved unit

`state/unit.<u>` lists every release a unit might be running; it collapses to one id after a successful restart and health check. More than 8 candidates holds the project. To resolve it:

1. In `--status`, find the unit marked `unresolved`.
2. If the unit is retired: `sudo systemctl disable --now <u>`, remove it from `SERVICES`, then `sudo -u deploy-my-api rm /data/my-api/state/unit.<u>`.
3. Otherwise find the release it really runs: `sudo readlink /proc/$(systemctl show -p MainPID --value <u>)/cwd` prints `…/releases/<id>[/subdir]`. Write that id as the deploy user: `echo <id> | sudo -u deploy-my-api tee /data/my-api/state/unit.<u>`.
4. `deploy.sh my-api --rollback <id>` to put every unit on one release, then `deploy.sh my-api --resume`.

## Database (staging hook)

For projects whose conf sources `hooks/mysql-dump-import.sh` (setup: [SETUP §3](docs/SETUP.md)). After each deploy whose dumps changed, the hook backs up the schemas to `APP_ROOT/shared/db-backups/` (last 3 kept) and imports the dumps. Without a known baseline it skips with `WARN baseline unknown: restore the DB, then --db-baseline <sha>, or run --import-db`.

- **Set the baseline** when the DB already matches a commit: `deploy.sh my-api --db-baseline <sha>` (the commit must have been fetched, so deploy once first).
- **Import now:** `deploy.sh my-api --import-db` imports the dumps of the release `current` points at. It **always leaves the project held**, even on success: check the app, then `--resume`.
- **Restore a backup:** `gunzip -c /data/my-api/shared/db-backups/<file>.sql.gz | mysql --defaults-extra-file=<DB_CNF>`.

**After an import failure or a crash during one** (held, link on the new release, units not restarted, DB state unknown), fix the cause or restore the DB from a backup, then either:
1. `deploy.sh my-api --import-db` (imports the release `current` points at), then `deploy.sh my-api --rollback <that id>` to restart the units onto it, then `deploy.sh my-api --resume`; or
2. after a restore to an older state: `deploy.sh my-api --db-baseline <sha of that state>`, then `deploy.sh my-api --rollback <deployed id>` and `deploy.sh my-api --resume`. That rollback rejects the held commit: push a fix or `--force` to retry it.

## After a crash, reboot or killed run

Nothing to do by hand. The next run (timer or manual) reads `state/journal` and recovers first, even if the project is disabled or inside its poll interval:
- an interrupted build is cleaned up;
- an interrupted switch or restart is rolled back, and that commit is rejected (push a new commit or `--force` to retry);
- an interrupted commit is finished;
- anything interrupted after `post_switch` ran is held ([When a project is held](#when-a-project-is-held)).

## Adding a project

```bash
sudo ./install.sh tool                     # once per VM (and to upgrade)
sudo ./install.sh node v22.23.5            # each Node version a project uses
sudo ./install.sh project my-api --app-root /data/my-api
```

`install.sh project` creates the users, dirs, deploy key and a starter conf, and prints the remaining manual steps: add the printed public key to the repo as a read-only deploy key, edit the conf, install the sudoers line with `visudo`, create the LIVE_LINK and shared paths, write the app units, then:

```bash
deploy.sh my-api --deploy                            # first deploy by hand
sudo systemctl enable --now vm-autodeploy@my-api.timer
```

Full detail: [SETUP §3](docs/SETUP.md).

## Removing a project

Order matters: no step may race a running deploy.

1. `sudo systemctl disable --now vm-autodeploy@my-api.timer`.
2. Wait until `systemctl is-active vm-autodeploy@my-api.service` prints `inactive` (a run ends within its 60 min timeout).
3. `sudo mv /etc/vm-autodeploy/my-api.conf /root/my-api.conf.removed`. Every `deploy.sh` mode needs the conf, so from here no new run can start.
4. As root, do the rest while holding the project lock and stopping at the first error. A run that read the conf just before step 3 finishes first, or gives up as busy:
   ```bash
   sudo flock /data/my-api/state/.lock bash -ec '
   	systemctl disable --now my-api@1.service my-api@2.service
   	cp -a /data/my-api/shared /root/my-api-shared.backup
   	rm -f /etc/sudoers.d/vm-autodeploy-my-api /etc/vm-autodeploy/keys/my-api /etc/vm-autodeploy/keys/my-api.pub
   	userdel deploy-my-api
   	userdel svc-my-api
   	rm -rf /data/my-api'
   ```
5. Remove the LIVE_LINK (`/srv/apps/my-api`), the app's unit files and the tick drop-in (`/etc/systemd/system/vm-autodeploy@my-api.service.d`), then `sudo systemctl daemon-reload`. Remove the deploy key from the GitHub repo.

## Exit codes

`deploy.sh`: 0 ok, skipped, or busy tick; 1 refusal or failure; 64 usage error or bad project name; 75 busy (a manual mode found another run holding the lock). Busy right after you killed a manual run means its build or hook may still be running: it keeps the lock until it finishes or `STEP_TIMEOUT` kills it, and the next run then recovers. Under the timer, systemd kills it at once. `vm-autodeploy`: deploy.sh's code for a single project; for `--all`, 1 if any project failed, else 75 if any was busy, else 0; `list` 1 if any row is an error; 64 usage. `install.sh`: 0 ok, 1 failure, 64 usage.

## Downtime, honestly

- A restart kills in-flight requests on that instance. nginx retries only idempotent requests on the other upstream, so a POST can fail.
- Set the nginx upstream to `max_fails=1 fail_timeout=10s`.
- Single-instance services get a few seconds of blip per deploy.
- Zero-downtime draining is out of scope.

## Documentation

- [docs/PLAN.md](docs/PLAN.md): the spec and design decisions (source of truth)
- [docs/INTERNALS.md](docs/INTERNALS.md): how `deploy.sh` and `install.sh` work (state files, journal, recovery, process model)
- [docs/SETUP.md](docs/SETUP.md): installing the tool, adding a project, running the tests
- [docs/STAGING.md](docs/STAGING.md): the staging-VM integration checklist (the gate before production)

## License

[MIT](LICENSE)
