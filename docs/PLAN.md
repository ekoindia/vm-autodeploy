# vm-autodeploy: build spec

Git-poll auto-deploy for Node.js projects on shared Linux VMs. No Docker. Free. One script serves every project; each project gets its own config.

Status: **spec, not built yet**.

## 1. Why

Small teams often deploy to their VMs with a hand-run script that clones the repo, stops the app, installs dependencies and starts it again. That approach has typical problems:
- every deploy re-clones everything, and the credentials often sit inside the script
- every instance gets stopped at once, so each deploy means downtime
- there's no error handling, so a failed clone or install still ships
- there's no rollback, and runtime files such as logs get wiped
- it runs as root

Goals:
- deploy automatically when a branch moves (e.g. `dev` → staging, `main` → production)
- many projects per VM, to keep costs down
- no Docker, to save RAM and disk
- simple to run and maintain; nothing beyond stock OS tools

## 2. Decisions

| Topic | Decision |
|---|---|
| Trigger | **git poll**. Default interval 5 min, set per project (`POLL_INTERVAL`). A webhook can come later |
| Scope | one tool for staging and production; the branch and settings come from each project's conf |
| Privilege | **never root**. Each project has its own deploy user. Root is used only for a sudoers whitelist of `systemctl restart <unit>` |
| Runtime | every app unit runs as a non-root service user |
| Targets | Ubuntu 24.04+ (or similar): bash 5, git ≥2.40, systemd ≥250, GNU coreutils/util-linux |
| DB changes | not the tool's job. An optional `post_switch` hook can import SQL dumps when they change; intended for staging, off by default |
| Not chosen | Docker; a GitHub Actions self-hosted runner (heavy agent, push-based); a webhook receiver (needs a public endpoint and a secret); off-the-shelf tools like Komodo or Coolify (they want to own Docker or the reverse proxy) |

## 3. Runtime prerequisites (all stock on Ubuntu 24.04)

Always needed: bash, git, ssh client, curl, flock, timeout, logger, tar, sudo, systemd. Also used, all from the base system: coreutils (`readlink`, `mktemp`, `sync`, `stat`…), util-linux `setsid`, procps `pgrep`/`ps`, `sed`, `gzip`.

Per project, as needed:
- Node from `/opt/node/<ver>`: official tarball, checksum pinned in this repo. `install.sh node` fetches it with curl and checks it with `sha256sum` (coreutils); the SHASUMS file's GPG signature isn't checked (gpg isn't a stock dependency), so the pins are only as good as the HTTPS fetch that made them
- npm (ships with Node)
- `mysql` / `mysqldump` client: only for the optional DB-dump hook
- a reverse proxy (e.g. nginx); not managed by this tool

## 4. Least privilege

- **Deploy user per project:** `deploy-<project>`, a system user with `nologin`. It runs fetch, build (including npm lifecycle scripts), switch, state and alerts. Because there's one user per project, a compromised build in one project can't read another project's deploy key, secrets or state.
- **Root does one thing:** `/etc/sudoers.d/vm-autodeploy-<project>`, which the operator installs via `visudo`:
  ```
  deploy-myapi ALL=(root) NOPASSWD: /usr/bin/systemctl restart myapi@1.service, /usr/bin/systemctl restart myapi@2.service
  ```
  The arguments are exact; there are no wildcards.
- **Service users** (`svc-<project>`) run the app. They're separate from the deploy user, so the app can't change its own code or the deploy state. App ports must be above 1024. Restarting a non-root unit therefore doesn't hand root to deployer-controlled code.
- **Ownership:**

  | Path | Owner / mode | Why |
  |---|---|---|
  | `/opt/vm-autodeploy/` (scripts) and parent dirs | root, 755 | deploy users can't modify the tool |
  | `/etc/vm-autodeploy/<p>.conf` | `root:deploy-<p>` 640; parent dir root 755 | readable, not writable: a deploy user can't change what deploys or restarts |
  | `/etc/vm-autodeploy/keys/<p>` | `deploy-<p>` 600 | GitHub read-only deploy key, one per repo |
  | `<APP_ROOT>/{repo.git,releases,state}` | `deploy-<p>`, 755 (state 750) | releases are world-readable, so `svc-<p>` can read code |
  | `<APP_ROOT>/shared/<path>` | per path, set by the operator: runtime-writable paths (logs, sqlite) `svc-<p>`; config files `root:svc-<p>` 640 | the app writes only what it must |
  | `<APP_ROOT>/shared/` itself; `shared/db-backups` | root 755; `deploy-<p>` 700, created by `install.sh project` for the DB hook | only root creates entries in `shared/`; the deploy user writes only DB backups there |
  | `LIVE_LINK` (e.g. `/srv/apps/myapi`) | root-owned static symlink → `<APP_ROOT>/current` | units never change |
  | `<APP_ROOT>/current` | `deploy-<p>` symlink, swapped atomically | |

- **Operator CLI** (`vm-autodeploy`, §8): runs as root but only dispatches. It runs `deploy.sh` as `deploy-<p>` (`sudo -n -H -u`), writes manual-run output to journald with `logger` and reads journald with fixed matches. It never sources a conf or reads a project's state.
- `deploy.sh` refuses to run if:
  - it's running as root
  - the conf, or any of its parent dirs up to `/`, is a symlink, isn't root-owned, or is group/world-writable. The path is checked as written, without resolving it, and before the conf is sourced. All conf keys are unset first, so the caller's environment can't fill in a missing key.
  - the project name doesn't match `^[a-z0-9-]+$`
- A conf may `source` other files (e.g. `/opt/vm-autodeploy/hooks/…`). The tool does not check them: **the operator** must keep every sourced file under the same rules as the conf (root-owned, not group/world-writable, no symlink anywhere in its path).
- No `set -x` anywhere. The tool never puts secrets in argv or in its own log lines. The webhook URL is passed to curl via `-K` config on stdin, never in argv.
- **Build and hook output is masked, best effort.** It's captured to a private temp file (`state/step.*`, mode 600) and filtered before reaching journald. The filter masks:
  - the value after `password`, `passwd`, `pwd`, `secret`, `token` or `api_key` / `api-key` followed by `=` or `:` (any case, with optional quotes and spaces);
  - the whole userinfo of `scheme://…@`.

  Output is printed only if masking succeeds, otherwise it's suppressed. Leftover raw files are removed at the start of every run. These patterns are the whole guarantee: **a project must not print any other secret** from its build or hooks.

## 5. Layout

```
/opt/vm-autodeploy/deploy.sh
/opt/vm-autodeploy/vm-autodeploy              # operator CLI (§8); /usr/local/bin/vm-autodeploy links to it
/opt/vm-autodeploy/hooks/                     # optional hook helpers (e.g. mysql-dump-import.sh)
/opt/vm-autodeploy/node-versions.sha256       # pinned checksums of Node tarballs
/etc/vm-autodeploy/<p>.conf
/etc/vm-autodeploy/known_hosts                # pinned GitHub SSH host keys
/etc/vm-autodeploy/keys/<p>
/etc/systemd/system/vm-autodeploy@.service    # User=deploy-%i, Type=oneshot, TimeoutStartSec=60min, ExecStart=deploy.sh %i --tick
/etc/systemd/system/vm-autodeploy@.timer      # OnCalendar=minutely, Persistent=false
/etc/systemd/system/vm-autodeploy@<p>.service.d/app-root.conf   # RequiresMountsFor=<APP_ROOT>, written by install.sh project
/etc/sudoers.d/vm-autodeploy-<p>

<APP_ROOT>/repo.git                             # bare repo; refs/deployed/<id> keeps retained commits reachable after force-push
<APP_ROOT>/releases/<id>/                       # id = <sha12>-<UTC yyyymmddTHHMMSS>-<4 random hex>
<APP_ROOT>/releases/<id>/.release               # sha=… id=… built_at=…  (identity of the tree)
<APP_ROOT>/current -> <APP_ROOT>/releases/<id>  # absolute target
<APP_ROOT>/shared/
<APP_ROOT>/state/
```

**Why template units instead of one shared tick script:** each project gets its own systemd unit instance. That gives:
- isolation (one hung project never blocks another)
- a hard timeout with process-group kill (`TimeoutStartSec` + `KillMode=control-group`), so npm, ssh, mysql and hooks die together
- per-project journald logs (`journalctl -u vm-autodeploy@<p>`)
- no overlapping runs: systemd never starts an instance that's still active

The timer fires every minute. `deploy.sh --tick` returns at once unless `POLL_INTERVAL` has elapsed since the **end** of the last poll (`state/last_poll`, written when the run finishes). Enabling a project = `systemctl enable --now vm-autodeploy@<p>.timer` (root, once).

## 6. Config (`/etc/vm-autodeploy/<p>.conf`, bash, sourced)

| Key | Required | Default | Meaning |
|---|---|---|---|
| `REPO` | ✓ | | `git@github.com:<org>/<repo>.git`. It goes into git's argv, so only these forms are accepted: `user@host:path`, `ssh://[user@]host[:port]/path`, or an absolute local path (`/…` or `file:///…`). That refuses passwords in the URL, query strings, `https://` and remote helpers (`ext::`). The check can't spot a token hidden in a host or path, so the operator must keep REPO free of secrets anywhere |
| `BRANCH` | ✓ | | e.g. `dev` (staging) / `main` (production) |
| `APP_ROOT` | ✓ | | e.g. `/data/myapi` |
| `SERVICES` | ✓ | | space-separated `unit\|health_url\|expect` (unit name: starts alphanumeric, `[A-Za-z0-9@._-]`, max 80 chars); expect = `2xx` (default; `unit\|url` and `unit\|url\|` both mean 2xx) or `any`. Restarted in order. Health URLs are http(s), and `user:pass@` is refused. They show up in curl argv and logs, so they must carry no credentials or tokens anywhere, query string included |
| `NODE_BIN` | ✓ | | e.g. `/opt/node/v22.23.5/bin` |
| `ENABLED` | | `yes` | `no` = `--tick` does nothing; manual commands still work |
| `POLL_INTERVAL` | | `300` | seconds |
| `APP_SUBDIR` | | | monorepo package dir, used as the cwd for the default build |
| `WATCH_PATHS` | | | if set, only changes under these paths trigger a deploy |
| `SHARED_PATHS_PRE` | | | paths linked from `shared/` **before** the build |
| `SHARED_PATHS` | | | paths linked from `shared/` **after** the build (survives `rimraf dist`) |
| `KEEP_RELEASES` | | `3` | |
| `HEALTH_TIMEOUT` | | `60` | seconds per unit |
| `STEP_TIMEOUT` | | `600` | seconds, per fetch/build/hook step |
| `ALERT_WEBHOOK_FILE` | | | file holding a Slack / Google Chat / Mattermost incoming-webhook URL |

Validation (refused with `conf error: <KEY> …`, exit 1):
- Numbers (`POLL_INTERVAL`, `KEEP_RELEASES`, `HEALTH_TIMEOUT`, `STEP_TIMEOUT`) must be decimal integers from 1 to 999999. Leading zeros are refused, since bash would read them as octal.
- `APP_ROOT` and `NODE_BIN` must be existing absolute dirs, and `BRANCH` must pass `git check-ref-format --branch`.
- Path keys (`APP_SUBDIR`, `WATCH_PATHS`, `SHARED_PATHS_PRE`, `SHARED_PATHS`, `DB_DUMP_DIR`, `DB_DUMP_FILES`) are optional and whitespace-separated, so paths can't contain spaces. Each entry must be relative, with no `..` component and no leading `:` (git pathspec magic). `APP_SUBDIR` and `DB_DUMP_DIR` take a single path.
- **Timeout budget:** `4×(STEP_TIMEOUT+10) + 2×units×(HEALTH_TIMEOUT+105) + 300` must be ≤ 3600s (the unit's `TimeoutStartSec`). That covers four timed steps (fetch, archive, build, hook) plus kill grace, and, per unit, a deploy and a rollback (health wait, last curl `-m`, restart `timeout -k 10 90`), plus 300s of untimed local work. A conf that would always be killed never starts. Defaults with 2 units come to 3400.

Optional functions:
- `build()`: default `npm ci && npm run build --if-present`, in `$APP_SUBDIR` or the root.
- `post_switch()`: e.g. the DB-dump import.

Hooks get `$RELEASE_DIR $OLD_SHA $NEW_SHA $OLD_ID $NEW_ID $STATE_DIR $APP_ROOT`.

## 7. State and crash safety

Files in `state/`:
- **Identity:** `deployed` (live release id), `last_good` (id), `previous` (the deployed id before the last commit; default `--rollback` target), `rejected` (sha).
- **Control:** `HOLD` (reason text), `last_poll`, `alerted_hold_at`, `lock_owner` (`pid=… since=…`, informational).
- **Per-unit intent:** `unit.<unit>` lists the releases that unit **may** be running: 1–8 ids, target first. It records intent, not a measurement.
  - **Before every switch of `current`** (deploy, rollback, recovery), the target id is added to the file of every configured unit **and** every existing `unit.*` file. A stale file, for a unit since removed from SERVICES, is included because that unit may still be running and restart by itself onto whatever `current` points to.
  - Before each restart, the target is added again.
  - Only after that unit's restart returned 0 **and** its health check passed is the file collapsed to the single target.
  - Going past 8 ids → held *before* switching ("too many unresolved releases").
  - **Operator rule:** to remove a unit from SERVICES, stop and disable it, then delete `state/unit.<u>`. Otherwise its file keeps accumulating releases, and after 8 more deploys, deploys hold.
- **DB:** `db_imported` (sha, or absent = unknown; only used by the DB hook).
- **Reporting:** `last_result` = `<epoch> <result> <ref>`, the last **recorded** deployment outcome: `deployed <id>`, `restarted <id>`, `restart-failed <id>`, `build-failed <sha12|id>`, `refused <sha12>`, `rolled-back <id>`, `held <id|->`, `manual-rollback <id>`. Written after the terminal journal record (and HOLD), read only by `--status`/`--summary`, never by recovery; a failed write only WARNs. Not written for fetch failures, skips, `--hold` or `--import-db`. A crash just before it is written leaves the previous value.
- **Write-ahead journal:** `journal` is one line:

  `op=deploy|rollback phase=<p> old=<id|-> new=<id|-> unit=<unit|-> hook=no|yes ts=<epoch>[ failed=<phase> reason=<text>]`

  - `hook=yes` from `imported` onwards: `post_switch` succeeded in this deploy, so code must never be rolled back automatically.
  - A `held` record carries the failed phase and a reason (sanitized to `[A-Za-z0-9 ._:@/=(),-]`, ≤ 200 chars). It's written atomically before the `HOLD` file, so recovery can recreate HOLD from it.
  - The file is ≤ 1 KiB (unit names are ≤ 80 chars).
  - It's validated with a full regex, and per phase, before anything is deleted: e.g. `building` must name a real `new` id, and `old` must match `deployed`. Invalid → "corrupt state: journal", exit 1, nothing touched.
- **Alert throttling:** `alerted_<key>_at` (epoch) for `hold`, `fetch` and `build`. A key alerts at most once an hour; a suppressed alert is still logged.

Rules:
- Every state write is `printf > tmp && sync tmp && mv tmp final && sync dir`.
- **Reading state** never sources or evaluates it. Before parsing, a file must be at most 512 bytes, contain no NUL, and hold exactly the expected number of newline-terminated lines (the final newline is required). Each line must fully match its regex: id `[0-9a-f]{12}-[0-9]{8}T[0-9]{6}-[0-9a-f]{4}`, sha 40 hex, epoch up to 12 digits (parsed base 10).
- `.release` is exactly `sha=<40 hex>`, `id=<id>`, `built_at=<YYYYmmddTHHMMSSZ>`. The id must equal the directory name, and the id's first 12 characters must equal the sha's.
- What happens when a file is invalid:
  - `deployed`, or its `.release`, invalid → "corrupt state", exit 1 (no guessing).
  - Unreadable state file → exit 1.
  - `rejected` invalid → WARN and ignore it.
  - `last_poll` invalid or in the future → treated as absent, so the run polls now.
  - `HOLD`: present means held. Only its first line is logged, with control characters stripped, max 200 chars.
- The journal is written **before** every side effect and set to `done` (or `held`) last. Any failed write, rename, link swap or sync aborts the run with the last in-progress record left in place. In that case nothing is marked done or rejected, and nothing is pruned.
- Phases, in order: `building → switching → importing → imported → restarting:<unit> → committing → done`, plus `rolling-back` and the terminal `held`.

**Reconcile** (start of every locking run, after taking the lock; first, before HOLD and the tick gate, so `ENABLED=no` and interval-gated ticks still recover). The record is validated before any side effect: a release id that isn't a valid release, `new` equal to `old`, or `old` not matching `deployed` (on `committing`, `deployed` may also already be `new`) → "corrupt state", exit 1, nothing touched. A recovery that rolls back or holds exits 1 without fetching; a replayed commit or cleaned-up build lets the requested mode continue.

| Interrupted record | Action |
|---|---|
| `building` | delete `releases/.staging-<new>`, and also `releases/<new>` unless it is the deployed id (a crash after the rename leaves an unpublished release). Journal `done` (live never changed). Any failed removal leaves the journal at `building` for the next run |
| `switching` (always `hook=no`) | roll back to `old` (the automatic rollback of §8 step 9, so `rejected=NEW`). This is idempotent whether or not the swap landed. First deploy → held |
| `importing` (hook outcome unknown) | **held**, link untouched; never re-import automatically |
| `imported` (`hook=yes`) | **held**, link untouched (old code against a changed DB needs a human) |
| `restarting:<u>`, `hook=no` | roll back to `old` (`rejected=NEW`); first deploy → held |
| `restarting:<u>`, `hook=yes` | **held**, link untouched |
| `rolling-back` (`op=deploy`, automatic) | redo the rollback; failure → held. `rejected` may already be written; it's rewritten with the same value |
| `committing` (any hook) | validate the record (new release and its `.release`, `current` → it, `old` a valid release when set), then replay the commit writes and prune, then done |
| `held` | recreate `HOLD` from the record's reason if it's missing; nothing else (idempotent) |
| `op=rollback phase=rolling-back` (manual) | the record must be exactly what `--rollback` writes (`old=<target>` a valid release, `new=<from id or ->`, `unit=-`, `hook=no`, no `failed=`), else corrupt. Redo the manual rollback with the recorded from, then exit 0 still held, whatever the mode (so a `--resume` that triggered the recovery can't clear the HOLD in the same run). Any other `op=rollback` phase except `done`/`held` is corrupt |

**A rollback during recovery rejects the interrupted commit.** A crash isn't proof the commit is bad, but a `rolling-back` record can't tell a health failure from a recovery, and retrying automatically risks a crash loop that restarts every unit twice per poll. The WARN alert names it; push a new commit or run `--force` to retry. Any hook outcome other than "never ran" (`importing`, `imported`, `hook=yes`) holds instead, and unexpected phase/hook combinations always land on the hold side.

Every switch of `current`, in deploy, rollback or recovery, goes through the same pin-then-switch step (see `unit.*` above).

## 8. `deploy.sh <p> [mode]`

Modes:

| Mode | What it does |
|---|---|
| `--tick` | timer-driven |
| `--deploy` | deploy now if the tip changed |
| `--redeploy` | like `--deploy`; when there's nothing to deploy (up to date, rejected tip, no `WATCH_PATHS` change), restart every unit onto the live release with health checks, no rebuild |
| `--force` | rebuild and deploy the tip even if it's unchanged or rejected; always a **new** id |
| `--rollback [id]` | default target: previous release |
| `--hold [reason]` / `--resume` | pause / un-pause deploys |
| `--import-db` | run the DB hook once, forced, for the release `current` points at; holds first and stays held |
| `--db-baseline <sha>` | record `db_imported` without importing, after a manual restore |
| `--status` | print state |
| `--summary` | print one machine-readable state line (for the operator CLI) |

No arguments prints the help text to stdout and exits 64; `-h`/`--help` prints it and exits 0. `deploy.sh <p>` without a mode is `--tick`.

**Every mode except `--status` and `--summary` takes the same `flock -E 75 -w 5 state/.lock`.** Busy → exit 0 (tick) or exit 75 (manual). Any other lock failure is an error (exit 1), never "busy". The holder writes `state/lock_owner` (`pid=… since=<epoch>`). A busy run reports it, warns when it's older than an hour, and treats a malformed or future value as "owner unknown" (the file is parsed strictly, never evaluated). Child processes inherit the lock fd on purpose: if `deploy.sh` dies, a surviving build or hook keeps the lock until its `timeout` kills it.

`--status` is read-only: it takes no lock, creates and cleans nothing ("not initialized" before the first run), and never fails on bad state: each field prints its value, `-` (absent), `invalid` or `unreadable`. It shows HOLD (masked), the journal, `current`, `deployed` (+ sha), `last_good`, `previous`, `rejected`, `db_imported`, `last_poll` (+ age) and every `unit.*` file, flagged `stale: not in SERVICES` and/or `unresolved: N candidates`. Its fields can be mid-deploy inconsistent.

`state/` is kept at 750 and `releases/` at 755. `repo.git` is created bare on first run, under the lock.

Exit codes: 0 ok, skipped, or busy tick; 1 refusal or failure; 64 usage error or bad project name; 75 busy (manual modes).

Flow for `--tick` / `--deploy` / `--force`:
1. Sanity checks (§4). Lock. Reconcile (§7): first, before HOLD and the tick gate.
2. `HOLD` present → re-alert at most hourly, exit 0. This applies to `--force` too; `--resume` first. Tick only: `ENABLED=no`, or less than `POLL_INTERVAL` since `last_poll` → exit 0 quietly.
3. **Fetch** (`timeout -k 10 $STEP_TIMEOUT`):
   - `GIT_SSH_COMMAND="ssh -i <key> -o IdentitiesOnly=yes -o UserKnownHostsFile=/etc/vm-autodeploy/known_hosts -o StrictHostKeyChecking=yes -o BatchMode=yes"`, with the paths quoted via `printf %q`. Also `GIT_TERMINAL_PROMPT=0`.
   - `git fetch --no-tags -- "$REPO" +refs/heads/$BRANCH:refs/heads/$BRANCH`. It fetches straight from the REPO URL: there's no `origin` remote, so a REPO edit applies on the next run.
   - A missing branch or a fetch error → WARN (throttled), exit 1. A local ref left from an earlier fetch is never used after a failed fetch.
   - `last_poll` is stamped by the EXIT trap **when the run ends**, after every fetch attempt, whether it worked or not. That way a long build doesn't shorten the interval, and a broken remote is retried once per interval rather than every minute. If that write fails, the run reports failure (exit 1) without masking an earlier error.
4. **Decide.** Each decision is logged as one line: `decide: deploy <sha12> (<reason>)` or `decide: skip (<reason>)`.
   - Set `NEW` = fetched tip and `CUR` = sha in `releases/$(deployed)/.release` (empty before the first deploy).
   - `--force` always deploys. Otherwise skip when `NEW == rejected` or `NEW == CUR`.
   - With `WATCH_PATHS`: `git diff --quiet CUR NEW -- $WATCH_PATHS`. Exit 0 → skip (the baseline stays `CUR`, so a later change still diffs against what's deployed). 1 → deploy. Anything else → treat as changed.
   - **Include every build input** in `WATCH_PATHS`: root `package.json`, lockfile, workspace deps.
5. **Build** (journal `building`) in `releases/.staging-<id>`:
   - **Refusal checks** read the commit itself, not the extracted tree, so `export-ignore` can't hide anything. `git ls-tree -r -z` (NUL-safe) is scanned for:
     - a root `.gitmodules` or any gitlink (mode 160000);
     - any `.gitattributes`, anywhere, with a non-comment line holding a `filter=lfs` token (any case, CR stripped). This is a token rule that also catches `[attr]` macros; it does not evaluate effective attributes.

     A hit sets `rejected=NEW` and sends CRIT. There's no HOLD: deterministic failures shouldn't block a fixed commit. A git error during inspection is a build failure, never "clean".
   - `git archive NEW | tar -x --no-same-owner --no-same-permissions` under `timeout -k 10 $STEP_TIMEOUT`. Pipefail is checked. Git trees can't encode `..` or a symlink followed by a file inside it.
   - **Steps** (`build()` now, `post_switch()` later) run in a child `bash` that re-sources the conf:
     - default build is `npm ci && npm run build --if-present`, with `PATH=$NODE_BIN:$PATH`;
     - working dir is staging or its `APP_SUBDIR`, which must exist and resolve inside staging;
     - exported env: `PROJECT APP_ROOT STATE_DIR RELEASE_DIR NEW_SHA NEW_ID OLD_SHA OLD_ID`. `RELEASE_DIR` is the staging dir during `build` and `releases/<id>` for hooks.
   - **Containment:** each step runs as `setsid timeout -k 10 $STEP_TIMEOUT …`, so `$!` is its own process group. After the step, the whole group is killed. That reaps background children a step left behind, which would otherwise keep the inherited lock and touch staging. If live (non-zombie) members remain 5s later, the step has failed.
   - **If `deploy.sh` itself is killed outside systemd:** a surviving child keeps the lock, so nothing can overlap it, and it dies at its timeout. That costs only liveness, and the stale-lock warning shows it. Timer runs are contained by systemd's cgroup. A descendant that `setsid`s out on its own, or that closes its inherited fds while staying alive (releasing the lock early), is out of scope: a step must not daemonize anything. The shipped DB hook does neither (the `mysql` client keeps its fds and its process group).
   - **Shared links:**
     - each entry `p` links `releases/…/p` → `$APP_ROOT/shared/p`;
     - the source must exist and resolve strictly inside `shared/`;
     - the destination's parent must resolve inside staging (canonical `readlink`), so a repo symlink or an earlier link can't redirect it, and overlapping entries like `dist dist/logs` are refused;
     - an existing destination is removed with `rm -rf` on the path itself, so a final symlink is never followed;
     - `.` and `..` components are refused at conf load.
   - Link `SHARED_PATHS_PRE`, run `build`, link `SHARED_PATHS`. Remove whatever sits at `.release`, then create it exclusively (`noclobber`) and fsync it. `mv -T` to `releases/<id>`, then fsync `releases/`.
   - **On failure:** remove staging and any unpublished `releases/<id>`, journal `done` (only after cleanup succeeded), throttled WARN, exit 1. Live is untouched, and the SHA is **not** rejected (transient errors retry next poll). If cleanup or the journal write fails, the journal stays `building` and the next run's reconcile finishes it.
6. **Switch** (journal `switching`): refused up front if `current` exists and isn't a symlink. First pin the new id for every unit; overflow → held, nothing switched. Then `ln -s <abs releases/id> current.tmp`, `mv -T current.tmp current`, fsync `APP_ROOT`.
7. **Hook** (journal `importing`): run `post_switch()` if defined, as a step like `build`: own process group, masked output, `RELEASE_DIR = releases/<id>`, cwd = the release.
   - Success → `hook=yes`, journal `imported`.
   - Failure → **held**, link left on the new release, no restarts (DB state unknown; a human decides).
8. **Rolling restart:** for each unit in SERVICES order:
   1. journal `restarting:<unit>`; add the target to `unit.<unit>`
   2. `timeout -k 10 90 sudo -n systemctl restart <unit>`. The argv is exact, with no `--`, so it matches the sudoers line. Unit names must match `^[A-Za-z0-9][A-Za-z0-9@._-]{0,79}$`.
   3. **Health check:**
      - `curl -q -s -o /dev/null --noproxy '*' -w '%{http_code}' -m <1..5> <url>`, every 2s until `HEALTH_TIMEOUT`;
      - it needs curl exit 0 and a 3-digit code: `2xx` = 200–299, `any` = any status except `000`;
      - `-q` ignores `~/.curlrc`, `--noproxy` stops proxy env from redirecting the check, and with no `-L` a redirect counts as its 3xx;
      - log messages name the unit, never the URL.
   4. collapse `unit.<unit>` to the new id

   Node resolves the main module's realpath at startup. A unit not yet restarted therefore keeps loading from **its own** release dir, so old and new code don't mix.
9. **Failure in step 8:**
   - First deploy → **held**.
   - `hook=yes` → **held**, link untouched.
   - Otherwise automatic rollback:
     - journal `rolling-back`;
     - check the old release (real dir, valid `.release`), else held;
     - pin, then switch back;
     - restart and health-check **every** unit onto `old`;
     - only after all pass: `rejected=NEW`, journal `done`, WARN, exit 1.
   - A rollback failure → **held** with `failed=rolling-back:<unit>`, link left where it is, no `rejected`. CRIT.
10. **Commit** (journal `committing`), in replay-safe order: `git update-ref refs/deployed/<id> NEW` → `deployed` → `last_good` → `previous=<old>` (if any) → clear `rejected` → **prune** → journal `done` → INFO alert.

**Prune** runs only as the last step of a commit (or its replay by reconcile): every configured unit was just restarted onto the new id and passed health. It never runs during a rollback, a hold or any other recovery.
- **What's kept:**
  - the `KEEP_RELEASES` newest (by the id's timestamp, then its random suffix);
  - `deployed`, `last_good` and `previous`;
  - every id in any `unit.*` file, configured or stale.
- **Fail-closed:** any of those state files invalid → prune skipped with a WARN.
- **Protected ids:** kept even if their dir is missing, and their refs are never deleted.
- **Candidates:** only real directories (not symlinks) whose name is a full release id; anything else in `releases/` is left alone.
- **Removal:** for each victim, `rm -rf` the dir, then delete `refs/deployed/<id>`. A ref left with neither a dir nor protection, e.g. after a crash between those two steps, is deleted next time. Any failure aborts with the journal still at `committing`. No `/proc` guessing.

**`--rollback [id]`:** makes release `<id>` (default: `previous`) live. Any valid release works: rolling back, re-restarting the deployed one, or rolling forward onto a held new release.
- A malformed id is a usage error (64); a missing release or no `previous` → exit 1, nothing written.
- Set `HOLD` ("manual rollback to <id>") **first**, so the next tick doesn't redeploy the bad tip. Then journal `op=rollback phase=rolling-back old=<target> new=<from>`, where from is the release `current` points at.
- Pin, switch, restart and health-check every unit, the same path as an automatic rollback. A failure → held (`op=rollback`, `failed=rolling-back[:<unit>]`), `deployed` unchanged.
- Then `refs/deployed/<id>` (a WARN if git can't write it), `deployed=<id>`, and **`rejected=<from's sha>`** when from is a release with a different sha, then journal `done` and a WARN alert. Rejecting the release rolled back from stops a `--resume` before the fix from redeploying that same commit; it says nothing about the branch tip if from was older. The next commit clears it, and `--force` overrides. `last_good` and `previous` aren't touched.
- Warn if `db_imported` is newer than the target's sha (`git merge-base --is-ancestor`; the DB isn't rolled back).
- A crash after HOLD but before the journal record cancels the rollback (HOLD only, nothing switched): run it again.

**`--hold [reason]`:** writes HOLD with the reason (default "held by operator") masked and sanitized like a `held` record's reason, sends INFO and stamps the HOLD throttle. The journal is untouched, so an automatic `held` record keeps its evidence.

**`--resume`:** clears HOLD only when one release is consistently live: `current` points at `releases/<deployed>` (both absent when nothing was ever deployed), and every configured unit's `unit.<u>` is absent or exactly `<deployed>`. Otherwise it refuses (exit 1, nothing changed) and says: make one release live with `--rollback <id>`, then `--resume`. A held first deploy therefore needs `--rollback <its id>`, or, if that release is broken, a manual cleanup (stop the units, delete `current` and `state/unit.*`). Stale `unit.*` files and a DB newer than the deployed release get a WARN each. Then, in this order: journal `done`, clear `alerted_hold_at`, remove HOLD. Not held → "not held", exit 0.

**`--redeploy`:** the `--deploy` flow up to **Decide**. Wherever `--deploy` would skip, it restarts instead:
- no `deployed` release → exit 1 ("nothing deployed yet");
- one release must be consistently live, by the same rule as `--resume` (`current` → `releases/<deployed>`, every configured `unit.<u>` absent or exactly `<deployed>`), else exit 1 with nothing restarted;
- each unit in SERVICES order: restart + health check onto `<deployed>` (§8 step 8: pin, restart, health, collapse). No build, no switch, no journal record: `current` never moves and every pin already names only `<deployed>`, so an interrupted restart leaves nothing to reconcile;
- the first failure stops there (later units untouched), `last_result=restart-failed`, CRIT, exit 1. **No HOLD and no rollback**: the release didn't change, so there's nothing to roll back to, and holding would block the fix's deploy. Success → `last_result=restarted`, INFO.

**`--summary`:** read-only like `--status` (no lock, nothing created). Prints exactly one line, every value validated state or a fixed word, never free text, matched against this grammar (`SUMMARY_RE`, carried byte-identical by the operator CLI) before printing:

`summary v1 enabled=(yes|no) held=(yes|no) live=(-|invalid|unreadable|<id>) result=<word> result_at=<epoch> result_ref=(-|<sha12>|<id>)` or `… result=(-|invalid|unreadable) result_at=- result_ref=-`, then ` last_poll=(-|invalid|unreadable|<epoch>)`.

`enabled` comes from the conf; an uninitialized project prints `-` for every state field. Fields can be mid-deploy inconsistent.

**`--import-db`:** needs a conf that sources the DB hook (§9), else exit 1. Imports the dumps of the release `current` points at (not `deployed`: after a deploy held at `importing`, `current` is the new release whose code expects the new dumps). `current` must be a symlink to a valid release, else exit 1 with nothing written.
- Writes HOLD (`import-db of <id>`) **first**, so a crash mid-import stays held. No journal record: like `--rollback`'s pre-journal window, there's nothing to redo automatically.
- Runs `mysql_dump_import --force` as a step (same containment and masking as `post_switch`): backup, import, `db_imported=<its sha>`, ignoring the baseline.
- Success → INFO; failure → HOLD reason `import-db of <id> failed, DB state unknown`, CRIT, exit 1. **Stays held either way**: the operator checks the app, then `--resume` (after a held deploy: `--rollback <id>` first, which restarts the units onto it).

**`--db-baseline <sha>`:** the argument must be 7–40 lowercase hex (else usage, 64) and resolve to a commit in `repo.git` (else exit 1; deploy once so it's fetched), because the hook diffs against it. Writes `db_imported=<full sha>`. No HOLD change, no alert.

**Operator CLI (`vm-autodeploy`):** a second script for people, run as root (`sudo vm-autodeploy <command>`). It only dispatches; deploy.sh stays the only code that reads confs and state, and still never runs as root.
- Commands: `list`; `status|deploy|redeploy|force|resume|import-db <p>`; `deploy|redeploy --all`; `rollback <p> [id]`; `hold <p> [reason]`; `db-baseline <p> <sha>`; `logs <p> [-f] [-n N] [--since TIME]`; `help` (no arguments: help, exit 64).
- Projects are the `/etc/vm-autodeploy/*.conf` names (sorted; names that don't match `^[a-z0-9][a-z0-9-]*$` are skipped with a WARN). No projects → "no projects configured", exit 0.
- Before running anything for `<p>`: root (else exit 1), a valid name (else 64), the conf exists, and `deploy-<p>` exists, isn't uid 0 and shares its uid with no other project's deploy user (else exit 1; in `--all` and `list` that project fails and the rest go on). Account isolation beyond that (e.g. groups) is a prerequisite that `install.sh project` sets up.
- It exports a fixed `PATH` and `LC_ALL=C`, so a sudoers grant can't pick which `sudo`, `journalctl` or `logger` root runs.
- A mode runs as `sudo -n -H -u deploy-<p> -- deploy.sh <p> --<mode> [args]` (sudo resets the environment and sets the target's groups). Output (stdout+stderr) is copied to the CLI's stdout and to `logger -t vm-autodeploy@<p>` in lines of at most 4096 bytes (longer lines are split), with control characters other than tab shown as `?`. The copy ignores SIGPIPE and write errors, and bash waits for every pipeline member, so a failing logger or closed terminal never kills a deploy; a capture failure only WARNs. The exit code is deploy.sh's. The tag is a convenience, not an authenticated audit trail.
- `--all` runs projects sequentially and never stops early. Exit 1 if any failed, else 75 if any was busy, else 0. `ENABLED` only gates the timer, so `--all` includes disabled projects.
- `list` runs `deploy.sh <p> --summary` under `timeout -k 5 30` and treats the output as untrusted: at most 1024 bytes (read through `head -c 1025`), no NUL, exactly one newline as the last byte, full match of `SUMMARY_RE`. Anything else, or a non-zero exit, is an `error` row; raw output is never shown. Columns: project, timer state (`systemctl is-active`), enabled, held, live, last result, its UTC time. Exit 1 if any row is an error.
- `logs` runs `journalctl -o short-iso -n <N, default 200> [-f] [--since=<T>] _SYSTEMD_UNIT=vm-autodeploy@<p>.service + SYSLOG_IDENTIFIER=vm-autodeploy@<p>`. Only `-f`, `-n 1..100000` and `--since` (`^[0-9A-Za-z][0-9A-Za-z :.+-]{0,39}$`) are accepted, once each; anything else is a usage error, so input can never become another option or match.
- Whoever may run it can deploy every project and read every project's logs.

**Alerts:** every alert line is masked (§4 patterns) before it reaches stderr, journald and the webhook. With `ALERT_WEBHOOK_FILE`, POST `{"text":"[LEVEL] <host> <p>: <msg>"}` with `curl -q -s -m 5 -K -` (URL on stdin, never in argv or logs). The file must hold exactly one newline-terminated `http(s)://` URL with no quotes, backslashes, spaces or control characters, else "webhook skipped". The body escapes `\`, `"` and every control byte (`\u00XX`), byte-wise. Failures are logged and non-fatal. With no webhook, alerts go to journald only. Levels: INFO = deployed or `--hold`, WARN = build/fetch failure or rollback, CRIT = HOLD. HOLD re-alerts at most hourly; the CRIT sent when a deploy holds counts as that hour's alert.

**Downtime, honestly:**
- A restart kills in-flight requests on that instance. nginx retries only idempotent requests on the other upstream, so a POST can fail.
- Set the nginx upstream to `max_fails=1 fail_timeout=10s`.
- Single-instance services get a few seconds of blip per deploy.
- Zero-downtime draining is out of scope.

## 9. Optional hook: MySQL dump import (`hooks/mysql-dump-import.sh`)

For staging databases rebuilt from SQL dumps kept in the repo. Off unless a conf sources the helper and calls `mysql_dump_import` from `post_switch()`. Not recommended for production.

Conf variables:

| Variable | Meaning |
|---|---|
| `DB_DUMP_DIR` | repo-relative dir with the dumps; changes here trigger an import |
| `DB_DUMP_FILES` | files to import, in order |
| `DB_BACKUP_SCHEMAS` | schemas to back up first |
| `DB_CNF` | `--defaults-extra-file` path (`root:deploy-<p>` 640) |
| `DB_SED` | optional `sed` expression applied to each dump before import, e.g. collation rewrites for an older MySQL |

Conf checks (when the conf sources the hook, at load, so a broken DB conf never starts a deploy): `DB_DUMP_DIR`, `DB_DUMP_FILES`, `DB_BACKUP_SCHEMAS` and `DB_CNF` are required; `DB_CNF` is an absolute path to an existing file (checked, never read); schema names match `[A-Za-z0-9_$]+` (they land in mysqldump's argv); every dump file is under `DB_DUMP_DIR/` (a file outside it would never trigger an import). `load_conf` also unsets `mysql_dump_import` first, so a function exported by the caller can't pass for the hook.

Behavior (`mysql_dump_import [--force]`; any failure returns non-zero, which holds the deploy at `importing`):
- **Baseline** (skipped by `--force`, i.e. `--import-db`):
  - `db_imported` absent → skip + WARN ("baseline unknown: restore the DB, then `--db-baseline <sha>`, or run `--import-db`")
  - read strictly (exactly `<40 hex>\n`), invalid → HOLD
  - otherwise `git diff --quiet db_imported NEW -- $DB_DUMP_DIR`: exit 0 → skip, 1 → import, error → HOLD
- **File check before touching the DB:** each dump must resolve (`readlink -f`) to a regular file inside the release, so a repo symlink can't feed an outside file (e.g. a key) to mysql, whose error would echo it.
- **Backup first:**
  - `mysqldump --defaults-extra-file=$DB_CNF --single-transaction --no-tablespaces --routines --events --databases $DB_BACKUP_SCHEMAS | gzip` (`--no-tablespaces`: tablespace info needs the global PROCESS privilege on MySQL ≥ 8.0.21 and a schema backup doesn't need it, so the DB user keeps schema privileges only) into `shared/db-backups/<UTC ts>-<rand>.sql.gz` (dir 700, file 600); the file is fsynced before its rename and the dir after it, and a failed fsync fails the hook, so no import starts without a durable backup, written as `.partial.*` and renamed on success; a failed partial is removed at once, a crash leftover on the next run
  - keep the new backup plus the 2 newest others (by name; the new one is kept by name, never by sort position)
  - check that free space is at least twice the last backup's size, else HOLD
  - `--single-transaction` is only consistent for InnoDB; MyISAM tables get a warning in the docs
- **Import:** each file in order, `mysql --defaults-extra-file=$DB_CNF < file`. With `DB_SED`, `sed --sandbox` (no `e`/`r`/`w`) writes a temp copy in `state/step.*` first, so a sed error stops before mysql starts on that file. Dumps must select their schema (`USE`, or `--databases` dumps), or `DB_CNF` sets `database=` under `[mysql]`. Write `db_imported=NEW` (tmp, fsync, rename) **after** all imports succeed.
- The import runs while old instances still serve traffic. That's acceptable for staging, and part of why prod shouldn't use this hook.
- `post_switch` is opaque, so a skipped import still counts as `hook=yes`: with the hook configured, a later health failure holds instead of rolling back (the conservative side).
- mysql's stderr is kept (masked): a syntax error may echo a dump fragment, but dumps are repo content, already readable in `releases/`.

## 10. Example confs (ship in `examples/`, no secrets)

Placeholder values are quoted (`REPO="git@github.com:<org>/…"`): unquoted, `<org>` is a shell redirect when the conf is sourced. An unedited example (install.sh's stub conf) must fail validation with `conf error: REPO must be …`.

```bash
# examples/api-two-instances.conf: plain Node API, two instances behind a load balancer, staging DB hook
REPO="git@github.com:<org>/my-api.git"
BRANCH=dev
APP_ROOT=/data/my-api
NODE_BIN=/opt/node/v22.23.5/bin
SHARED_PATHS="logs"                                  # app writes these at runtime; shared dirs owned by svc-my-api
SERVICES="my-api@1.service|http://127.0.0.1:3001/healthz|2xx my-api@2.service|http://127.0.0.1:3002/healthz|2xx"
source /opt/vm-autodeploy/hooks/mysql-dump-import.sh
DB_DUMP_DIR=db/dumps
DB_DUMP_FILES="db/dumps/schema.sql db/dumps/seed.sql"
DB_BACKUP_SCHEMAS="my_api"
DB_CNF=/etc/vm-autodeploy/my-api.my.cnf
post_switch(){ mysql_dump_import; }

# examples/single-build.conf: one instance, transpiled into dist/, config file kept outside git
REPO="git@github.com:<org>/my-service.git"
BRANCH=main
APP_ROOT=/data/my-service
NODE_BIN=/opt/node/v24.23.0/bin
SHARED_PATHS="dist/logs dist/config/local.js"        # linked after the build replaced dist/
SERVICES="my-service.service|http://127.0.0.1:3100/healthz|2xx"

# examples/monorepo-package.conf: one package of an npm-workspaces monorepo
REPO="git@github.com:<org>/my-platform.git"
BRANCH=main
APP_ROOT=/data/my-backend
NODE_BIN=/opt/node/v26.14.0/bin
APP_SUBDIR=packages/backend
WATCH_PATHS="packages/backend packages/shared package.json package-lock.json"
SHARED_PATHS_PRE="packages/backend/.env"
build(){ npm ci -w @my-org/backend --include-workspace-root && npm run build -w @my-org/backend; }
SERVICES="my-backend.service|http://127.0.0.1:3200/readyz|2xx"
```

Unit examples (`systemd/examples/`), all with `User=svc-<p>`, `Restart=on-failure` and `WorkingDirectory=<LIVE_LINK>[/subdir]`:
- `my-api@.service`: template; instance `%i` gets its port and env from `EnvironmentFile=/etc/my-api/%i.env`.
- `my-service.service`: single instance, `WorkingDirectory=…/dist`.
- `my-backend.service`: monorepo package, `WorkingDirectory=…/packages/backend`.

## 11. Files to build

```
deploy.sh                 # the tool, one file (target ~1,000 lines)
vm-autodeploy             # operator CLI (§8), root, dispatch only
install.sh                # root, idempotent. Install the tool + units, add a project:
                          #   install.sh tool              → /opt/vm-autodeploy (incl. hooks/ and the CLI), units, known_hosts,
                          #                                  /usr/local/bin/vm-autodeploy link (absent → created, ours → kept,
                          #                                  anything else → refused before any change)
                          #   install.sh node <ver>        → /opt/node/<ver>, sha256 checked against the installed node-versions.sha256
                          #                                  (run `tool` first)
                          #   install.sh project <p> --app-root <dir>
                          #                                → users deploy-<p>/svc-<p>, dirs + perms, deploy key (prints pubkey),
                          #                                  conf from example if absent, prints the sudoers line for visudo
                          #   Trust-checks every dir it writes into before creating it; never chowns an existing path
                          #   inside a deploy-owned dir (verifies it and prints the fix instead); keys and confs are
                          #   never overwritten.
hooks/mysql-dump-import.sh
node-versions.sha256      # latest v22, v24, v26 for linux x64 + arm64 (.tar.gz), from nodejs.org SHASUMS256.txt
known_hosts               # GitHub's published SSH host keys, incl. [ssh.github.com]:443 (REPO=ssh://git@ssh.github.com:443/… fallback)
systemd/vm-autodeploy@.service
systemd/vm-autodeploy@.timer
systemd/examples/{my-api@.service,my-service.service,my-backend.service}
examples/{api-two-instances,single-build,monorepo-package}.conf
test/test.sh              # assert-based, stubs on PATH, temp git repo; no framework. Exit 0 pass, 1 fail, 77 prereqs missing
test/stubs/{sudo,systemctl,curl,mysql,mysqldump,npm,logger,id,ssh,useradd,getent,chown,stat,journalctl}  # + _lib.sh (call log, per-call .seq outcomes); npm also records its cwd; chown records owners that stat reports
README.md                 # operate: status, logs, deploy now, rollback, HOLD/resume, DB restore, add project
LICENSE                   # MIT
```

## 12. Tests (`test/test.sh`, must pass before any VM install)

Local temp dir and a fake `origin` git repo. The stubs log their calls and can be told to fail. Health comes from a stub `curl` whose status code is set per case.

Cases:
1. first deploy OK; first deploy health-fail → HOLD + CRIT
2. no-op tick; tick inside `POLL_INTERVAL` → no fetch; `ENABLED=no` → nothing
3. `WATCH_PATHS`: unrelated commit skipped, then a related commit deploys (diff against `deployed`)
4. build failure → live unchanged, not rejected, retried next tick
5. health failure on unit 2 → rollback of both, `rejected` set, not retried; a new commit deploys
6. rollback health failure → HOLD
7. `--force` on the live sha → new id, old dir untouched
8. force-push to the branch → deploys the new tip; old `refs/deployed/*` still resolve
9. concurrent runs → the second exits on the lock
10. `kill -9` in each journal phase → the next run reconciles per the §7 table
11. DB hook: unknown baseline → skip + WARN; dump unchanged → skip; dump changed → backup + import + `db_imported`; import fails → HOLD; kill during `importing` → HOLD
12. `--rollback` → HOLD set, `deployed` updated; `--resume` clears it
13. prune keeps newest N + `deployed` + `last_good` + `unit.*` ids
14. refuses to run as root; refuses a group-writable conf; rejects a bad project name
15. secrets masked in the log output of a failing hook
16. help: no arguments → help + 64, `--help` → 0
17. `--redeploy`: unchanged, rejected tip and outside-`WATCH_PATHS` tips restart without a build; a new commit deploys; restart or health failure → CRIT, no HOLD, later units untouched, a later commit still deploys; killed mid-restart → nothing to reconcile; mixed live state or nothing deployed → refused; held → nothing; busy → 75
18. `last_result` for every outcome (incl. an interrupted build recovered later); a failed write is non-fatal; `--status` shows it with its age; `--summary` matches its grammar for initialized, uninitialized, held, invalid and unreadable state
19. operator CLI: help and usage; root required; bad names; deploy-user identity checks; one project (sudo argv, terminal + journald copy, exit codes 0/1/75); failing logger or terminal doesn't change the exit code; `--all` aggregates busy and failed; no projects; `list` rows, timer state, `SUMMARY_RE` identical in both scripts, hostile `--summary` output → `error`; `logs` fixed matches and option allowlist; install link created, kept, refused
20. example confs: each passes validation once its placeholders are filled; unedited, each is refused on `REPO` with no shell error from sourcing

Coverage limits of the unprivileged suite:
- It can't create a root-owned conf, so "root-owned conf accepted" is exercised only through root-owned ancestors (`/`, `/home`) and the staging-VM run.
- It must run as a non-root user, from a checkout whose ancestors pass the same trust rule. It refuses otherwise and names the offending path.

Integration (on a staging VM, before the first real project): a throwaway project with real systemd units, a real nginx upstream and two instances. Covers deploy, rollback, and killing the deploy unit mid-run. Checklist: [docs/STAGING.md](STAGING.md).

## 13. Non-goals / later

- Webhook trigger (instant deploys). Gating on CI status (use branch protection on the deploy branch instead).
- Zero-downtime connection draining.
- DB migrations beyond the optional dump-import hook.
- A UI. `state/` is plain files, and journald is the log.
