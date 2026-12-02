# vm-autodeploy staging gate

A hand-run checklist that puts the tool through real systemd, sudo, nginx and MySQL on a **throwaway** VM, before the first real project ([PLAN](PLAN.md) §12). The unit suite stubs all of those; this doesn't.

The gate passes when every box below is ticked on one tool commit. If an **Expect** doesn't match, stop, keep the VM as it is, and record what you saw.

Rules:
- Use a throwaway Ubuntu 24.04 VM and a throwaway GitHub repo. Never use a VM that runs real projects.
- Names here are placeholders: project `demo-api`, `<org>`, ports 3001, 3002 and 3080. Write results (hostnames, versions, timings) in your private runbook, never in this repo.
- Messages are quoted as deploy.sh prints them, with `<id>`, `<sha12>` and `<host>` as placeholders. Reasons of automatic holds are sanitized, so a `;` shows as `_`; commas stay.

## 0. The throwaway app

Create a private repo `<org>/demo-api` with these files on branch `dev`. Each scenario below is one push that adds or removes a **switch file** in the repo root:

| Switch file | Effect |
|---|---|
| `fail-build` | build exits 1 |
| `slow-build` | build sleeps that many seconds |
| `fail-health` | `/healthz` returns 503 |
| `slow-start` | `/healthz` returns 503 for that many seconds after start |
| `slow-hook` | `post_switch` sleeps that many seconds after the import (step 9 only) |

`server.js` (no dependencies). `__dirname` is the real release dir, because Node resolves the main module's realpath, so each instance reports the release it really runs:

```js
// demo-api: throwaway app for the vm-autodeploy staging gate.
const fs = require('fs'), http = require('http'), path = require('path');
const here = (name) => path.join(__dirname, name);
const release = fs.readFileSync(here('.release'), 'utf8').match(/^id=(.*)$/m)[1];
const slowStart = fs.existsSync(here('slow-start')) ? Number(fs.readFileSync(here('slow-start'), 'utf8')) : 0;
const started = Date.now();
http.createServer((req, res) => {
	if (req.url === '/healthz') {
		const ok = !fs.existsSync(here('fail-health')) && Date.now() - started >= slowStart * 1000;
		res.writeHead(ok ? 200 : 503);
		return res.end(ok ? 'ok\n' : 'not ready\n');
	}
	res.writeHead(200, { 'content-type': 'text/plain' });
	res.end(`${release} port=${process.env.PORT}\n`);
}).listen(Number(process.env.PORT), '127.0.0.1');
```

`package.json`, plus a lockfile, so the default `npm ci && npm run build` really runs:

```json
{ "name": "demo-api", "version": "1.0.0", "private": true, "scripts": { "build": "sh build.sh" } }
```

`package-lock.json`:

```json
{ "name": "demo-api", "version": "1.0.0", "lockfileVersion": 3, "requires": true,
  "packages": { "": { "name": "demo-api", "version": "1.0.0" } } }
```

`build.sh`:

```sh
set -e
echo "build: token=not-a-real-secret"   # the journal must show token=***
if [ -f slow-build ]; then sleep "$(cat slow-build)"; fi
if [ -f fail-build ]; then echo "build: failing on purpose" >&2; exit 1; fi
```

`db/dumps/schema.sql` (version `v1`; step 9 bumps the `'v1'`). It drops and recreates everything, so it can be imported again and again:

```sql
CREATE DATABASE IF NOT EXISTS demo_api;
USE demo_api;
DROP TABLE IF EXISTS items, ticks;
CREATE TABLE items (id INT PRIMARY KEY, name VARCHAR(40) NOT NULL) ENGINE=InnoDB;
CREATE TABLE ticks (at DATETIME NOT NULL) ENGINE=InnoDB;
INSERT INTO items VALUES (1, 'v1');
DROP EVENT IF EXISTS ev_tick;
CREATE EVENT ev_tick ON SCHEDULE EVERY 1 MINUTE DO INSERT INTO ticks VALUES (NOW());
```

## Shell helpers (paste once on the VM, in the shell you run the checklist from)

```bash
deploy.sh() { sudo -u deploy-demo-api /opt/vm-autodeploy/deploy.sh "$@"; }  # same convention as the README
st() { deploy.sh demo-api --status; }
phase_is() { st | grep -q "^journal: .*phase=$1 "; }
health_is() { [[ "$(curl -s -o /dev/null -m 2 -w '%{http_code}' "http://127.0.0.1:$1/healthz")" == "$2" ]]; }
gone() { ! pgrep -u deploy-demo-api >/dev/null; }
wait_for() { local end=$((SECONDS + $1)); shift; until "$@"; do ((SECONDS < end)) || { echo TIMEOUT; return 1; }; sleep 0.5; done; }
ids() { curl -s 127.0.0.1:3001/; curl -s 127.0.0.1:3002/; }
poll_now() { sudo -u deploy-demo-api rm -f /srv/vm-autodeploy/demo-api/state/last_poll; }
```

How runs are started:
- Most steps use manual modes (`deploy.sh demo-api --deploy` …). They ignore `POLL_INTERVAL`, print to the terminal and are deterministic.
- `sudo systemctl start vm-autodeploy@demo-api.service` runs a real `--tick` under systemd. It's used only where systemd itself is under test, after `poll_now`, so the tick never skips on the poll interval.
- The timer stays disabled except in step 5.
- A `wait_for` that prints `TIMEOUT` fails the step.

## 1. Unit suite on the VM

- [ ] As a non-root user, in a checkout of the tool commit under test: `bash test/test.sh` → `0 failed` (PLAN §12: it must pass before any VM install). Record the commit: `git rev-parse HEAD`.

## 2. Install

- [ ] `sudo apt install nginx mysql-server`, then `sudo ./install.sh tool` and `sudo ./install.sh node v22.23.5`.
- [ ] `sudo ./install.sh project demo-api --app-root /srv/vm-autodeploy/demo-api` → prints the public key and the next steps. Add the key to the repo as a **read-only** deploy key.
- [ ] Replace `/etc/vm-autodeploy/demo-api.conf` (keep `root:deploy-demo-api` 640) with:
  ```bash
  REPO=git@github.com:<org>/demo-api.git
  BRANCH=dev
  APP_ROOT=/srv/vm-autodeploy/demo-api
  NODE_BIN=/opt/node/v22.23.5/bin
  SHARED_PATHS="logs"
  SERVICES="demo-api@1.service|http://127.0.0.1:3001/healthz|2xx demo-api@2.service|http://127.0.0.1:3002/healthz|2xx"
  ```
- [ ] `sudo visudo -f /etc/sudoers.d/vm-autodeploy-demo-api`:
  ```
  deploy-demo-api ALL=(root) NOPASSWD: /usr/bin/systemctl restart demo-api@1.service, /usr/bin/systemctl restart demo-api@2.service
  ```
- [ ] Link and shared path: `sudo mkdir -p /srv/apps && sudo ln -s /srv/vm-autodeploy/demo-api/current /srv/apps/demo-api`, and `sudo install -d -o svc-demo-api -g svc-demo-api -m 750 /srv/vm-autodeploy/demo-api/shared/logs`.
- [ ] App units: copy `systemd/examples/my-api@.service` to `/etc/systemd/system/demo-api@.service`, replacing `my-api` with `demo-api` (`ExecStart=/opt/node/v22.23.5/bin/node server.js`). Write `/etc/demo-api/1.env` (`PORT=3001`) and `/etc/demo-api/2.env` (`PORT=3002`). Then `sudo systemctl daemon-reload && sudo systemctl enable demo-api@1.service demo-api@2.service`; don't start them, the first deploy does.
- [ ] nginx: `/etc/nginx/sites-available/demo-api`, linked into `sites-enabled/`:
  ```nginx
  upstream demo_api {
  	server 127.0.0.1:3001 max_fails=1 fail_timeout=10s;
  	server 127.0.0.1:3002 max_fails=1 fail_timeout=10s;
  }
  server {
  	listen 127.0.0.1:3080;
  	location / { proxy_pass http://demo_api; }
  }
  ```
  `sudo nginx -t && sudo systemctl reload nginx`.

## 3. Real-root checks (the suite can't run these)

- [ ] `sudo /opt/vm-autodeploy/deploy.sh demo-api --status` → `refusing to run as root`.
- [ ] `sudo chmod 660 /etc/vm-autodeploy/demo-api.conf; st` → `untrusted conf: /etc/vm-autodeploy/demo-api.conf is group/world-writable`. Then `sudo chmod 640 …; st` → `demo-api (read without the lock; fields can be mid-deploy inconsistent)` and every field `-` (a root-owned conf is accepted).
- [ ] `sudo -u deploy-demo-api sudo -n systemctl restart nginx.service` → refused by sudo (the whitelist is exact).

## 4. First deploy: fails, then succeeds

- [ ] Push `fail-health`. `deploy.sh demo-api --deploy` → `decide: deploy <sha12> (first deploy)`, then `[CRIT] <host> demo-api: held: first deploy of <id> failed: health check of demo-api@1.service failed`, exit 1.
- [ ] `deploy.sh demo-api --resume` → `resume refused: current is /srv/vm-autodeploy/demo-api/releases/<id> but deployed is absent; …`.
- [ ] Clean up as the README says:
  ```bash
  sudo systemctl stop demo-api@1.service demo-api@2.service
  sudo -u deploy-demo-api rm /srv/vm-autodeploy/demo-api/current
  sudo -u deploy-demo-api sh -c 'rm -f /srv/vm-autodeploy/demo-api/state/unit.*'
  ```
  Then `deploy.sh demo-api --resume` → `resumed: deploys continue on the next run`.
- [ ] Push the removal of `fail-health`. `--deploy` → `[INFO] <host> demo-api: deployed <id> (<sha12>)`. `st` is healthy (README, "Reading `--status`"). `ids` prints that id twice (ports 3001 and 3002), and `curl -s 127.0.0.1:3080/` prints it too.
- [ ] `ps -o user= -C node` → only `svc-demo-api`.

## 5. Timer, journald and live traffic

- [ ] Add `POLL_INTERVAL=60` to the conf, then `sudo systemctl enable --now vm-autodeploy@demo-api.timer`.
- [ ] Start traffic through nginx:
  ```bash
  while sleep 0.1; do echo "$(date +%T.%N | cut -c1-12) $(curl -s -o /dev/null -m 5 -w '%{http_code}' 127.0.0.1:3080/)"; done > ~/demo-traffic.log &
  ```
- [ ] Push any commit. Within about 2 minutes, `journalctl -u vm-autodeploy@demo-api --since -5min` shows `decide: deploy <sha12> (new commit)`, `build: token=***` and the INFO `deployed …`. `journalctl -u vm-autodeploy@demo-api | grep -c not-a-real-secret` → `0`.
- [ ] `kill %1; awk '$2 != 200' ~/demo-traffic.log`. Expected: nothing (nginx retries GETs on the other instance). The step passes if any failures are isolated, with no run of failures longer than 2 s. Record the count.
- [ ] `sudo systemctl disable --now vm-autodeploy@demo-api.timer`, and remove `POLL_INTERVAL` from the conf.

## 6. Failures that leave live untouched

- [ ] Push `fail-build`. `--deploy` → `[WARN] … build of <sha12> failed: build step failed (rc 1)`, exit 1. `st`: `current` and `deployed` unchanged, `rejected: -`; `ids` unchanged.
- [ ] `--deploy` again → it builds again (`decide: deploy …`) and fails again; the WARN is now `(alert suppressed: sent within the last hour)`. Push the removal, then `--deploy` → deployed.
- [ ] Push `fail-health`. `--deploy` → `[WARN] … rolled back <sha12> (<new id>) to <old id>: health check of demo-api@1.service failed`, exit 1. `ids` prints the old id twice, and `st` shows `rejected:` that sha.
- [ ] `--deploy` → `decide: skip (<sha12> was rejected)`. Push the removal, then `--deploy` → deployed, `rejected: -`.

## 7. Rollback, hold and resume

- [ ] `deploy.sh demo-api --rollback` → `[WARN] … manual rollback to <previous id> done; held until --resume`. `ids` prints the previous id twice, and `st` shows `held: manual rollback to <id>`.
- [ ] `--deploy` → `held: manual rollback to <id>; run --resume to clear`, and nothing is fetched.
- [ ] `--resume` → resumed. `--deploy` → `decide: skip (<sha12> was rejected)` (a rollback rejects the commit it rolled back from).
- [ ] `--force` → `decide: deploy <sha12> (forced)`, then deployed under a new id, `rejected: -`.
- [ ] `deploy.sh demo-api --hold "staging test"` → `[INFO] … held by operator: staging test`. Push a commit; `--deploy` → `held: staging test; run --resume to clear`. `--resume`, then `--deploy` → deployed.

## 8. Kill the deploy unit mid-run

systemd kills the whole cgroup (`KillMode=control-group`), npm and sleep included. The run that follows recovers first ([PLAN](PLAN.md) §7).

**During `building`:**
- [ ] Push `slow-build` containing `120`. Run `poll_now; sudo systemctl start --no-block vm-autodeploy@demo-api.service`.
- [ ] `wait_for 120 phase_is building && wait_for 60 pgrep -u deploy-demo-api -x sleep` (the build really is running), then `sudo systemctl kill -s KILL vm-autodeploy@demo-api.service`.
- [ ] `wait_for 15 gone` (no process of the deploy user left); `st` shows `phase=building`.
- [ ] Push the removal. `--deploy` → `recovering interrupted build <id>`, then it deploys the new tip. `ls -a /srv/vm-autodeploy/demo-api/releases/` shows no `.staging-*`.

**During `restarting` (no hook yet, so a rollback is expected):**
- [ ] Push `slow-start` containing `40` (under the default `HEALTH_TIMEOUT` of 60). `poll_now; sudo systemctl start --no-block vm-autodeploy@demo-api.service`.
- [ ] `wait_for 120 phase_is restarting:demo-api@1.service && wait_for 60 health_is 3001 503` (unit 1 restarted, health wait in progress), then kill as above, and `wait_for 15 gone`.
- [ ] `--deploy` → `recovering interrupted restarting:demo-api@1.service of <id>`, then `[WARN] … rolled back <sha12> (<id>) to <old id>: interrupted at restarting:demo-api@1.service`, exit 1. `ids` prints the old id twice, and `st` shows `rejected:` that sha.
- [ ] Push the removal, then `--deploy` → deployed.

`switching` and `committing` are too short to hit by hand, and a killed manual run (outside systemd) is covered by the suite (`t_build_parent_killed`).

## 9. Database hook, and a restore with a scheduled event

The tool commit must include the `--no-tablespaces` backup fix; without it, also grant `PROCESS ON *.*` to the DB user.

- [ ] Set up MySQL:
  ```sql
  -- run with: sudo mysql
  SET PERSIST event_scheduler = ON;
  CREATE DATABASE demo_api;
  CREATE USER 'demo_api'@'127.0.0.1' IDENTIFIED BY '<password>';
  GRANT ALL ON demo_api.* TO 'demo_api'@'127.0.0.1';
  ```
- [ ] Create `/etc/vm-autodeploy/demo-api.my.cnf` (`root:deploy-demo-api` 640, contents as in [SETUP](SETUP.md) §3, `host=127.0.0.1`, no `database=`). `sudo ls -ld /srv/vm-autodeploy/demo-api/shared/db-backups` → `drwx------ … deploy-demo-api deploy-demo-api` (`install.sh project` created it). Then:
  ```bash
  q() { sudo -u deploy-demo-api mysql --defaults-extra-file=/etc/vm-autodeploy/demo-api.my.cnf demo_api -e "$1"; }
  ```
- [ ] Add to the conf (the `slow-hook` sleep is for this checklist only; the hook's cwd is the release):
  ```bash
  source /opt/vm-autodeploy/hooks/mysql-dump-import.sh
  DB_DUMP_DIR=db/dumps
  DB_DUMP_FILES="db/dumps/schema.sql"
  DB_BACKUP_SCHEMAS="demo_api"
  DB_CNF=/etc/vm-autodeploy/demo-api.my.cnf
  post_switch(){ mysql_dump_import || return; if [ -f slow-hook ]; then sleep "$(cat slow-hook)"; fi; }
  ```
- [ ] `--force` → the hook prints `WARN baseline unknown: restore the DB, then --db-baseline <sha>, or run --import-db`, and the deploy goes through.
- [ ] `deploy.sh demo-api --import-db` → `[INFO] … DB imported from <id> (<sha12>); held until --resume`.
  - `q 'SHOW EVENTS'` lists `ev_tick` as `ENABLED`, and `q 'SELECT name FROM items'` → `v1`.
  - `st` shows `db_imported:` that sha.
  - Then `--resume`.
- [ ] Change `'v1'` to `'v2'` in the dump and push. `--deploy` → `backed up demo_api to db-backups/<file>` and `imported 1 dump file(s) at <sha12>`, then deployed; `items` → `v2`. `sudo ls -la /srv/vm-autodeploy/demo-api/shared/db-backups/` → dir `drwx------`, file `-rw-------`.

**Restore with the event:**
- [ ] Damage the DB: `q "DROP EVENT ev_tick; UPDATE items SET name = 'broken'"`.
- [ ] Restore the backup as the deploy user:
  ```bash
  sudo -u deploy-demo-api sh -c 'gunzip -c "$1" | mysql --defaults-extra-file=/etc/vm-autodeploy/demo-api.my.cnf' _ /srv/vm-autodeploy/demo-api/shared/db-backups/<file>
  ```
- [ ] `items` → `v1`, `SHOW EVENTS` lists `ev_tick` as `ENABLED` again, and `q 'SELECT COUNT(*) FROM ticks'` grows within 2 minutes (the event runs).
- [ ] `deploy.sh demo-api --db-baseline <v1 sha>` → `st` shows `db_imported:` the v1 sha. Then `--import-db` (→ `v2`) and `--resume`.

**Kill during `importing` (the hook ran, so a hold is expected, not a rollback):**
- [ ] Change the dump to `'v3'`, add `slow-hook` containing `60`, and push. `poll_now; sudo systemctl start --no-block vm-autodeploy@demo-api.service`.
- [ ] `wait_for 120 phase_is importing && wait_for 120 pgrep -u deploy-demo-api -x sleep`, then kill, and `wait_for 15 gone` (no mysql or sleep left).
- [ ] `--deploy` → `[CRIT] … held: deploy of <id> interrupted at importing_ DB state unknown, link left on it`, exit 1.
- [ ] Recover by the README's path 1: `--import-db`, then `--rollback <that id>`, then `--resume`. `items` → `v3`, and `ids` prints that id twice.

**Hook failure:**
- [ ] Break the dump (e.g. `INSERT INTO items VALUES (1, 'v4'` with no closing parenthesis), remove `slow-hook`, and push.
- [ ] `--deploy` → the masked mysql error, then `[CRIT] … held: post_switch failed for <id>_ link left on it`.
- [ ] `--resume` → `resume refused: current is /srv/vm-autodeploy/demo-api/releases/<new id> but deployed is <old id>; …`.
- [ ] Recover by the README's path 2:
  - restore the newest backup (taken just before the failed import);
  - `--db-baseline <v3 sha>`;
  - `--rollback <deployed id>`, which rejects the broken commit;
  - `--resume`.

  Expect `items` → `v3`.
- [ ] Fix the dump (`'v4'`) and push. `--deploy` → imported, deployed.

**App fails after the hook:**
- [ ] Push `fail-health`, leaving the dump unchanged. `--deploy` → the hook skips (`skip: no dump changes since <sha12>`), then `[CRIT] … held: deploy of <id> failed after post_switch: health check of demo-api@1.service failed`. With the hook configured, there's no automatic rollback (PLAN §9).
- [ ] Back out: `--rollback <old id>`, then `--resume`. No DB-newer WARN: `db_imported` is still v4, which the old release contains.
- [ ] Push the removal, then `--deploy` → deployed.

## 10. Operator CLI (`vm-autodeploy`)

- [ ] `vm-autodeploy` → the help text, exit 64. `vm-autodeploy list` as your normal user → `vm-autodeploy: run as root (sudo vm-autodeploy ...)`, exit 1.
- [ ] `sudo vm-autodeploy list` → one `demo-api` row: `TIMER inactive`, `ENABLED yes`, `HELD no`, `LIVE` = the `deployed:` id in `st`, `LAST-RESULT deployed` and a UTC time that matches the last deploy.
- [ ] Note the PIDs (`systemctl show -p MainPID --value demo-api@1.service demo-api@2.service`). With nothing pushed, `sudo vm-autodeploy redeploy demo-api` → `decide: restart (up to date at <sha12>)` and `[INFO] <host> demo-api: restarted <id> (nothing new to deploy)`. Both PIDs changed, `ids` still prints the same id twice, and `list` shows `restarted`.
- [ ] `sudo vm-autodeploy logs demo-api -n 100` shows that manual run (identifier `vm-autodeploy@demo-api`) and the step 5 timer runs (unit `vm-autodeploy@demo-api.service`), and no other unit's lines (the `+` match is an OR of exactly those two). `sudo vm-autodeploy logs demo-api -o json` → usage, exit 64.
- [ ] Busy: push `slow-build` containing `60`, `poll_now; sudo systemctl start --no-block vm-autodeploy@demo-api.service`, `wait_for 120 phase_is building`, then `sudo vm-autodeploy deploy --all` → `demo-api: busy`, exit 75. `wait_for 300 phase_is done`, push the removal, then `sudo vm-autodeploy deploy --all` → `demo-api: ok`, exit 0.

## 11. Teardown

- [ ] Run the README's "Removing a project" for `demo-api`, step by step (it also removes `shared/` with the backups).
- [ ] `sudo mysql -e "DROP DATABASE demo_api; DROP USER 'demo_api'@'127.0.0.1'"`.
- [ ] Remove the nginx site and `/etc/demo-api/`, then reload nginx. Delete the deploy key and the throwaway repo on GitHub.
- [ ] `getent passwd deploy-demo-api svc-demo-api` → empty. `/srv/vm-autodeploy/demo-api` and `/etc/sudoers.d/vm-autodeploy-demo-api` are gone.

## 12. Record

In the private runbook, record:
- the date and the tool commit;
- the Ubuntu, MySQL, nginx and Node versions;
- the step 5 traffic count;
- any step that didn't match.

Once a run passes, flip the "not for production" status lines (README, SETUP, PLAN header) in a separate commit.
