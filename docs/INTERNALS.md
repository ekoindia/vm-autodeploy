# vm-autodeploy internals

How `deploy.sh` works, for maintainers. The spec and rationale live in [PLAN.md](PLAN.md); this file describes the code as built. Operators should read the README instead.

**Build status:** phases a–h are done: harness, sanity checks and lock, fetch and decide, build, switch, restart, rollback, commit and prune, recovery of interrupted deploys, operator modes (`--hold`, `--resume`, `--rollback`, `--status`, `--import-db`, `--db-baseline`), webhook alerts and the MySQL dump hook. Still to come:
- i: `install.sh` and the systemd units.

## 1. Shape of the script

One bash file, about 1,150 lines, plus the optional `hooks/mysql-dump-import.sh` (§11). It runs with `set -Eeuo pipefail` and `umask 022`. It's organised in sections, in this order:

| Section | Main functions |
|---|---|
| arguments and conf | `parse_args`, `check_trusted_path`, `load_conf`, `validate_conf`, `validate_db_conf`, `parse_services` |
| state and lock | `write_state`, `read_lines`, `read_state`, `release_sha`, `journal`, `clear_state`, `sanitize`, `hold_deploy`, `stamp_hold`, `alert`, `send_webhook`, `alert_throttled`, `take_lock` |
| fetch and decide | `hold_reason`, `check_hold`, `tick_gate`, `fetch`, `load_current`, `decide` |
| reconcile | `reconcile`, `recover_building`, `recover_deploy`, `recover_rollback`, `recover_held` |
| build | `inside`, `mask`, `run_step`, `check_commit`, `link_shared`, `build_release` |
| switch, restart, rollback, commit, prune | `pin_unit`, `pin_all`, `switch_to`, `health_ok`, `restart_unit`, `deploy_failed`, `restore_release`, `rollback_deploy`, `prune`, `commit_release`, `deploy_release` |
| operator modes | `is_configured`, `warn_db_newer`, `hold_mode`, `resume_mode`, `manual_rollback`, `rollback_mode`, `import_db_mode`, `db_baseline_mode`, `status_value`, `show_status` |
| main | `main` |

**Test seams:** three lines near the top are fixed in the installed tool and patched only in the test suite's copy:

```bash
ETC_DIR=/etc/vm-autodeploy   # where <project>.conf, keys/ and known_hosts live
TRUSTED_UID=0                # conf owner allowed besides root
test_hook() { :; }           # fault injection point (no-op)
```

There's no environment variable that changes them. `fault <id>` calls `test_hook "<id>"` and `test_hook "<id>#<n>"`, where `n` counts occurrences of that id in the run, so tests can kill or fail the process at an exact point.

## 2. One run, start to finish (`--tick` / `--deploy` / `--force`)

1. **Arguments** → usage error exits 64.
2. **Refuse root** (`id -u`), **validate the project name** (`^[a-z0-9-]+$`).
3. **Conf trust:**
   - walk `$ETC_DIR/<p>.conf` and every ancestor up to `/` as written, without resolving;
   - any symlink, any owner other than root or `TRUSTED_UID`, or any group/world write bit → exit 1;
   - all conf keys are `unset` before `source`, so the environment can't fill a missing key.
4. **Validate the conf:**
   - required keys, then bounded decimal numbers;
   - path lists: relative, no `.`/`..`, no leading `:`;
   - REPO allowlist: `user@host:path`, `ssh://…`, or an absolute local path;
   - SERVICES: unit names ≤ 80 chars starting alphanumeric, http(s) health URLs without credentials;
   - timeout budget ≤ 3600s.
5. `--status` stops here (read-only, takes no lock).
6. **Directories and lock:** `mkdir releases/ state/`, `chmod 750 state`, then the lock: `flock -E 75 -w 5` on fd 9.
   - The fd is inherited by child processes on purpose.
   - Contention: a tick exits 0, a manual run exits 75; any other lock error exits 1.
   - `state/lock_owner` records the holder.
7. `git init --bare repo.git` on the first run.
8. **`reconcile`:** removes leftover raw step logs (`state/step.*`, `state/mask.*`), then acts on the journal (§5). It runs before the HOLD check and the tick gate, so a disabled or interval-gated tick still recovers. A recovery that rolls back or holds exits 1 here.
9. Modes `--hold`, `--resume`, `--rollback`, `--import-db` and `--db-baseline` branch off here (§10). For the deploy modes, **`check_hold`:** if `state/HOLD` exists, re-alert CRIT at most hourly, log it (masked) and exit 0.
10. **`tick_gate`** (tick only): `ENABLED=no`, or less than `POLL_INTERVAL` since `last_poll` → exit 0 quietly.
11. **`fetch`:**
    - `timeout -k 10 $STEP_TIMEOUT git fetch --no-tags -- "$REPO" +refs/heads/B:refs/heads/B`, with pinned ssh options and `GIT_TERMINAL_PROMPT=0`;
    - failure → throttled WARN, exit 1;
    - `last_poll` is stamped by the EXIT trap when the run ends.
12. **`decide`:** `NEW` = fetched tip, `CUR` = sha of the deployed release.
    - `--force` → deploy.
    - Otherwise skip if `NEW` is rejected or equal to `CUR`.
    - `WATCH_PATHS` → `git diff --quiet CUR NEW -- paths`.
13. Refuse if `current` exists and isn't a symlink.
14. **`build_release`** (journal `building`):
    - commit inspection: no gitlinks, no `.gitmodules`, no `filter=lfs` token in any `.gitattributes` → otherwise rejected + CRIT;
    - `git archive | tar -x` into `releases/.staging-<id>`;
    - `SHARED_PATHS_PRE` links, `build()` via `run_step`, `SHARED_PATHS` links;
    - `.release`, then `mv -T` to `releases/<id>`.
15. **`deploy_release`**:
    - pin the new id for every unit;
    - journal `switching` → `switch_to`;
    - optional `post_switch` (`importing` → `imported`, sets `hook=yes`);
    - per unit: journal `restarting:<u>` → `restart_unit`;
    - all ok → `commit_release`; any failure → `deploy_failed`.
16. **`commit_release`** (journal `committing`): ref → `deployed` → `last_good` → `previous` → clear `rejected` → `prune` → journal `done` → INFO alert. Exit 0.

## 3. State files (`$APP_ROOT/state/`, mode 750)

Every write goes through `write_state`: tmp file → fsync → `fault tmp:<name>` → `mv -f` → fsync dir → `fault write:<name>`. Every read goes through `read_lines` / `read_state`. Before parsing, a file must have a bounded size, no NUL, exactly N newline-terminated lines and a full regex match. Nothing is ever sourced or evaluated.

| File | Content | When invalid |
|---|---|---|
| `deployed` | release id of the live release | "corrupt state", exit 1 |
| `last_good` | release id | prune skipped (WARN) |
| `previous` | deployed id before the last commit | prune skipped |
| `rejected` | sha that failed health and was rolled back, or that a manual `--rollback` rolled back from (skipped until a new commit) | WARN, ignored |
| `HOLD` | reason (first line, sanitized when logged) | presence = held |
| `last_poll` | epoch of the last completed fetch attempt | treated as absent |
| `alerted_<key>_at` | epoch of the last alert for `fetch` / `build` / `hold` | treated as absent |
| `lock_owner` | `pid=… since=…` | "owner unknown" |
| `unit.<unit>` | 1–8 release ids, target first (intent, §6) | corrupt → abort before switching; prune skipped |
| `db_imported` | sha whose dumps the DB holds; written by the DB hook (its own tmp/fsync/rename, §11) or `--db-baseline` | hook fails (deploy held); `--status` prints `invalid` |
| `journal` | one record (§4), ≤ 1 KiB | "corrupt state: journal", exit 1, nothing touched |

Release ids look like `<sha12>-<UTC yyyymmddTHHMMSS>-<4 hex>`. Each release has a `.release` file of exactly three lines: `sha=`, `id=` (equal to the directory name), `built_at=`.

## 4. The journal

```
op=deploy|rollback phase=<p> old=<id|-> new=<id|-> unit=<unit|-> hook=no|yes ts=<epoch>[ failed=<phase> reason=<text>]
```

- It's written before every side effect: `building`, `switching`, `importing`, `imported`, `restarting:<unit>`, `rolling-back`, `committing`, then `done` or `held`.
- `hook=yes` is set from `imported` onwards. It tells recovery that `post_switch` (e.g. a DB import) succeeded, so code must never be rolled back automatically.
- `held` is terminal. It stores the failed phase and a reason sanitized to `[A-Za-z0-9 ._:@/=(),-]` (≤ 200 chars).
- `hold_deploy` writes the `held` record first, then `HOLD`, then the CRIT alert. If the process dies between those writes, `recover_held` recreates `HOLD` from the record.

## 5. Recovery (`reconcile`)

| Record | What happens |
|---|---|
| none / `done` | nothing |
| `building` | validate `old` against `deployed` and `new` as a real id; remove `releases/.staging-<new>` and the unpublished `releases/<new>` (never the deployed one); journal `done`; the run continues |
| `held` | recreate `HOLD` from the reason if missing; the run then stops at `check_hold` |
| `switching`, `restarting:<u>` with `hook=no` | `rollback_deploy` to `old`: journal `rolling-back`, `pin_all`, switch, restart and health-check every unit, `rejected=NEW`, `done`, WARN, exit 1. First deploy (`old=-`) → held |
| `rolling-back` | `rollback_deploy` again (idempotent; `rejected` rewritten with the same sha) |
| `importing`, `imported`, or any phase with `hook=yes` | `hold_deploy`: held, link untouched, exit 1 |
| `committing` | `commit_release` again (ref, `deployed`, `last_good`, `previous`, clear `rejected`, prune, `done`, INFO); the run continues |
| `op=rollback phase=rolling-back` | `recover_rollback`: the record must match what `manual_rollback` writes (else corrupt); redo it with the recorded from, then exit 0, still held |
| any other `op=rollback` phase | "corrupt state", exit 1 |

`recover_deploy` validates before it touches anything; a failure is "corrupt state", exit 1:
- `new` names a valid release (`release_sha`) and differs from `old`;
- `deployed` equals `old` (absent when `old=-`); on `committing` it may already equal `new`;
- on `committing` only: `current` points at `releases/<new>`, and `old`, when set, is a valid release (replay writes `previous=old` and prune protects it);
- an unknown phase name.

Recovery never needs its own switch code: every rollback goes through `rollback_deploy`, so it pins every configured and stale unit before switching and holds on overflow, exactly like an automatic rollback. A rollback during recovery rejects the interrupted commit (PLAN §7 explains why); push a new commit or `--force` to retry it.

Every in-progress phase is idempotent to replay, and a recovery can itself be interrupted at any point: its own journal writes (`rolling-back`, `held`, `committing`) leave a record the next run handles the same way. The order of writes in §2 is chosen for that.

## 6. Units, restarts and the `unit.*` intent files

`unit.<u>` names every release the unit might be running:
- **Before any switch of `current`:** `pin_all` adds the target id to every configured unit's file **and** every existing `unit.*` file. A unit removed from SERVICES may still be running, and can restart by itself onto whatever `current` points to.
- **Before each restart:** `restart_unit` adds the target again.
- **Collapse:** only after `sudo -n systemctl restart` returned 0 **and** `health_ok` passed is the file collapsed to the single target.
- **Overflow:** more than 8 ids → held before switching.

That's why prune can trust these files: a release some process might use is always named somewhere. Removing a unit for good means stopping and disabling it and deleting `state/unit.<u>`.

`health_ok` runs `curl -q -s -o /dev/null --noproxy '*' -w '%{http_code}' -m <1..5> <url>` every 2s until `HEALTH_TIMEOUT`. A pass needs curl exit 0 and a 3-digit code: 200–299 for `2xx`, anything but `000` for `any`.

## 7. Failure handling

| Situation | Result |
|---|---|
| fetch fails | throttled WARN, exit 1; retried next poll |
| build or archive fails, timeout, path refusal | cleanup, journal `done`, throttled WARN, exit 1; **not** rejected |
| commit holds a submodule or LFS | `rejected=sha`, CRIT, exit 1 (no HOLD) |
| more than 8 unresolved releases for a unit | held before switching |
| `post_switch` fails | held, link on the new release, no restarts |
| restart or health fails, first deploy | held |
| restart or health fails, `hook=yes` | held, link untouched |
| restart or health fails, otherwise | automatic rollback; success → `rejected=NEW`, WARN; failure → held |
| any state write, link swap, sync, ref or prune failure | abort (exit 1), journal left at the in-progress phase for recovery |
| run killed mid-deploy (kill -9, reboot, systemd timeout) | next run recovers from the journal (§5) |

Every alert line is masked first, then goes to stderr, `logger -t vm-autodeploy` (journald) and, with `ALERT_WEBHOOK_FILE`, the webhook (`send_webhook`: URL on curl's stdin via `-K -`, JSON body with every control byte `\u`-escaped under `LC_ALL=C`; failures logged, never fatal). Fetch, build and hold alerts are throttled hourly per key (`alerted_<key>_at`); `hold_deploy` and `--hold` stamp the hold key, `--resume` clears it.

## 8. Child processes (`run_step`)

`build` (and `post_switch`) run as:

```bash
PATH="$NODE_BIN:$PATH" setsid timeout -k 10 "$STEP_TIMEOUT" bash -c 'source conf; cd dir; <fn> [args]' &
```

`run_step <fn> <dir> [args...]` passes the extra args to the function (`--import-db` uses it for `mysql_dump_import --force`), so no flag travels through the environment.

- **Its own process group:** `setsid` makes the step's pid also its process-group id.
- **Reaping:** after `wait`, `kill -KILL -- -<pid>` removes anything the step left behind. If a live (non-zombie) member remains after 5s, the step has failed.
- **Output:** goes to a private temp file (`state/step.*`, mode 600). It's masked: values of `password`, `passwd`, `pwd`, `secret`, `token`, `api_key`, and URL userinfo. It's printed only if masking succeeded.
- **Env passed to the step:** `PROJECT APP_ROOT STATE_DIR RELEASE_DIR NEW_SHA NEW_ID OLD_SHA OLD_ID`.

If `deploy.sh` itself is killed during a manual run, a surviving child keeps the inherited lock until its own `timeout` fires. That blocks new runs but never lets them overlap. Under systemd, the unit's cgroup kill covers this.

## 9. Prune

Prune runs only at the end of a commit. It keeps:
- the `KEEP_RELEASES` newest (by id timestamp, then random suffix);
- `deployed`, `last_good` and `previous`;
- every id in every `unit.*` file.

If a protecting file is invalid, prune is skipped. For each victim it removes the dir, then `refs/deployed/<id>`. A ref left without a dir and without protection is removed later. Protected ids keep their refs even if the dir is missing. `refs/deployed/<id>` keeps deployed commits reachable after a force-push or gc.

## 10. Operator modes

All take the lock and run `reconcile` first, so they never act on a half-finished deploy.
- **`--hold [reason]`** (`hold_mode`): HOLD = `sanitize(reason)` (masked, journal-safe chars, ≤ 200); INFO alert; the journal is untouched.
- **`--resume`** (`resume_mode`): refuses unless `current` → `releases/<deployed>` (both absent when never deployed) and each configured unit's pin is absent or exactly `<deployed>`. Then WARNs for stale `unit.*` files and a DB newer than the deployed sha, writes journal `done`, clears `alerted_hold_at`, removes HOLD. A crash between steps leaves HOLD in place, so it's safe to run again.
- **`--rollback [id]`** (`rollback_mode` → `manual_rollback`): HOLD first, journal `op=rollback phase=rolling-back old=<target> new=<from>`, `restore_release` (the same pin + switch + restart + health path as `rollback_deploy`), then ref, `deployed`, `rejected=<from's sha>` when it differs, journal `done`, `warn_db_newer`, WARN. `recover_rollback` replays it after a crash.
- **`--import-db`** (`import_db_mode`): needs `mysql_dump_import` defined by the conf. Target = the release `current` points at (a valid release, else exit 1, nothing written). HOLD `import-db of <id>` first, then `run_step mysql_dump_import <release> --force` with `RELEASE_DIR/NEW_ID/NEW_SHA` set to it and `OLD_*` empty. Success → INFO; failure → HOLD `import-db of <id> failed, DB state unknown`, CRIT, exit 1. Both stamp `alerted_hold_at`, and it stays held. No journal record: HOLD-first is the crash guard.
- **`--db-baseline <sha>`** (`db_baseline_mode`): `parse_args` already required 7–40 hex; `git rev-parse --verify --quiet "<sha>^{commit}"` in repo.git resolves it (unknown or ambiguous → exit 1), then `write_state db_imported`.
- **`--status`** (`show_status`): runs before `mkdir`, the lock and `reconcile`, and never sets `POLL_ATTEMPTED`, so nothing is written. `status_value` reads each field in a subshell, so an unreadable file prints `unreadable` instead of exiting.

Held deploy, operator procedure: `--status` to see where the link and pins are, then `--rollback <deployed id>` (back) or `--rollback <held id>` (forward), then `--resume` once the cause is fixed.

## 11. DB hook (`hooks/mysql-dump-import.sh`)

A sourced file defining `mysql_dump_import [--force]` and its `_db_*` helpers. It runs only inside a step (conf `post_switch(){ mysql_dump_import; }`, or `--import-db`), so it gets the step's process group, timeout, masked output and `PATH=$NODE_BIN:$PATH`. It sets `local -; set -o pipefail` and checks every command explicitly, because it's often called where errexit is off. `validate_db_conf` in deploy.sh checks its conf keys at load.

| Helper | Does |
|---|---|
| `_db_should_import` | 0 import, 1 skip (prints WARN "baseline unknown" or "skip: no dump changes since …"), 2 error. Strict `db_imported` read, then `git diff --quiet <base> NEW_SHA -- DB_DUMP_DIR` in `repo.git` |
| `_db_check_files` | every dump `readlink -f`s to a regular file inside the release |
| `_db_backup` | `shared/db-backups` (700), free space ≥ 2× the newest backup, `mysqldump … --databases … \| gzip` to `.partial.*` (removed on failure), rename to `<ts>-<mktemp suffix>.sql.gz`, keep it + the 2 newest older ones |
| `_db_import_files` | per file: optional `sed --sandbox` to `state/step.*`, then `mysql --defaults-extra-file=$DB_CNF <file` |
| `_db_record` | `db_imported=NEW_SHA` (tmp, fsync, rename, dir fsync), only after every import |

Every failure prints `mysql_dump_import: <what>` and returns 1; the deploy then holds at `importing` (§7). `DB_CNF` only ever appears as `--defaults-extra-file=<path>` in the client argv; the tool never reads it.

## 12. Tests

- **Runner:** `test/test.sh` runs each `t_*` case in a fresh `bash` process and a fresh dir under `test/tmp/`.
- **Stubs:** `test/stubs/` shadow `sudo systemctl curl mysql mysqldump npm logger id ssh`, and a case aborts unless every one of them is a stub.
- **How stubs decide outcomes:**
  - `*.seq` files script per-call results;
  - `systemctl` records which release a unit runs (`running.<u>`). Its `F` mode means the restart took effect but the command still reported failure;
  - `curl` derives its health result from the running release's `health.<unit>` file, `curl_force`, or `curl.seq`. `T` means timeout.
- **Fault injection:** `DIE_AT=<point>` kills the patched copy with SIGKILL at a fault point; `FAIL_AT=<point>` makes it fail there.
- **DB hook tests** (`t_db_*`, `t_import_db_*`) source the real hook. A fake `df` (free space) or a slow fake `mysql` (crash mid-import) goes in the fixture's `node/bin`, which is first on the step's PATH, so no extra stubs are needed.
- **Recovery tests** (`t_recover_*`) kill at each fault point, check the next run converges, then require a further run to change nothing (`assert_noop_rerun` compares a snapshot of state, link, releases, refs and restarts). Double crashes arm a second `DIE_AT` in the recovery run. Group kills start deploy.sh under `setsid` and kill the whole process group (plus the hook's own group), like the unit's control-group kill.

Point names used so far:
- `tmp:<state file>`, `write:<state file>`, `clear:<state file>`
- `build:extracted`, `build:renamed`, `build:synced`, `step:mask`
- `switch:linked`, `switch:swapped`, `switch:synced`
- `restart:<u>`, `restarted:<u>`
- `commit:ref`, `prune:dir`, `prune:ref`

How to run the suite is in [SETUP.md](SETUP.md#running-the-tests).
