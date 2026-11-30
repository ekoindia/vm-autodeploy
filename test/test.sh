#!/usr/bin/env bash
# vm-autodeploy test suite: assert-based, stubs on PATH, temp git repos, no framework.
# Usage: bash test/test.sh [case...]   (case = test function name without the t_ prefix)
# Exit: 0 all passed; 1 any failure or unknown case; 77 prerequisites missing (nothing ran).
set -Eeuo pipefail
umask 022

TEST_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
TEST_FILE="$TEST_DIR/$(basename "${BASH_SOURCE[0]}")"
ROOT_DIR=$(dirname "$TEST_DIR")
STUBS_DIR="$TEST_DIR/stubs"
TMP_BASE=${VMAD_TEST_TMP:-$TEST_DIR/tmp}
PASSED=0
FAILED=0
CURRENT_DIR=

# Print one line per missing prerequisite; no output means ready.
missing_prereqs() {
	((BASH_VERSINFO[0] >= 5)) || echo "bash >= 5"
	timeout --version 2>/dev/null | grep -q GNU || echo "GNU timeout (coreutils)"
	mv --version 2>/dev/null | grep -q GNU || echo "GNU mv (coreutils)"
	flock -w 1 /dev/null true 2>/dev/null || echo "flock (util-linux)"
	git --version >/dev/null 2>&1 || echo "git"
}

# ---------- assertions ----------

# Abort the current case with a message.
fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}

# Assert two strings are equal.
assert_eq() { [[ "$1" == "$2" ]] || fail "${3:-assert_eq}: expected [$2], got [$1]"; }

# Assert a path exists (a dangling symlink counts).
assert_file() { [[ -e "$1" || -L "$1" ]] || fail "missing: $1"; }

# Assert a path does not exist.
assert_no_file() { [[ ! -e "$1" && ! -L "$1" ]] || fail "unexpected: $1"; }

# Assert a file has a line matching an extended regex.
assert_grep() { grep -qE -- "$2" "$1" 2>/dev/null || fail "no /$2/ in $1"; }

# Assert a file has no line matching an extended regex (a missing file passes).
assert_no_grep() { ! grep -qE -- "$2" "$1" 2>/dev/null || fail "unexpected /$2/ in $1"; }

# Run a command; exit code goes to RC, combined output to $OUT.
run() {
	RC=0
	"$@" >"$OUT" 2>&1 || RC=$?
}

# Assert the exit code captured by the last run.
assert_rc() { [[ "$RC" == "$1" ]] || fail "expected rc $1, got $RC; output: $(head -c 2000 "$OUT")"; }

# ---------- fixture ----------

# Build the per-case fixture: stub state, origin repo with one commit, app root, etc dir, node bin.
setup_case() {
	CASE_DIR=$1
	TEST_UID=$(id -u)
	OUT="$CASE_DIR/out"
	ORIGIN="$CASE_DIR/origin"
	APP_ROOT="$CASE_DIR/app"
	ETC="$CASE_DIR/etc"
	export STUB_STATE="$CASE_DIR/stub" STUB_LOG="$CASE_DIR/stub/calls.log" STUB_APP_ROOT="$APP_ROOT"
	export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
	export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
	export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
	export PATH="$STUBS_DIR:$PATH"
	local stub
	for stub in sudo systemctl curl mysql mysqldump npm logger id; do
		[[ "$(command -v "$stub")" == "$STUBS_DIR/$stub" ]] || fail "stub $stub not on PATH; refusing to run real commands"
	done
	mkdir -p "$STUB_STATE" "$APP_ROOT/shared" "$ETC" "$CASE_DIR/node/bin"
	chmod 755 "$ETC"
	[[ "$TEST_UID" != 0 ]] || fail "run the suite as a non-root user"
	assert_trusted_chain "$ETC"
	: >"$STUB_LOG"
	git init -q -b main "$ORIGIN"
	origin_commit README.md "fixture" >/dev/null
}

# Fail unless <path> and every ancestor is a non-symlink owned by root or the test user, without g/o write.
# Same rule deploy.sh applies to its conf; a fixture failing it would make every valid-conf test fail.
assert_trusted_chain() {
	local path=$1 owner mode
	while :; do
		[[ ! -L "$path" ]] || fail "fixture path has a symlink component: $path"
		read -r owner mode < <(stat -c '%u %a' -- "$path")
		[[ "$owner" == 0 || "$owner" == "$TEST_UID" ]] || fail "fixture ancestor $path owned by uid $owner"
		(((8#$mode & 8#022) == 0)) || fail "fixture ancestor $path is group/world-writable ($mode)"
		[[ "$path" == / ]] && break
		path=$(dirname "$path")
	done
}

# Commit <file> with <content> to origin's current branch; print the new sha.
origin_commit() {
	mkdir -p "$(dirname "$ORIGIN/$1")"
	printf '%s\n' "$2" >"$ORIGIN/$1"
	git -C "$ORIGIN" add -- "$1"
	git -C "$ORIGIN" commit -q -m "${3:-update $1}"
	git -C "$ORIGIN" rev-parse HEAD
}

# Simulate a force-push: drop the tip, then commit <file> <content> on its parent; print the new sha.
origin_rewrite() {
	git -C "$ORIGIN" reset -q --hard HEAD~1
	origin_commit "$@"
}

# Write $ETC/test.conf (mode 640): a working base conf plus any extra lines given as arguments.
# Sourcing it creates $CASE_DIR/sourced, so refusal tests can prove the conf never ran.
write_conf() {
	{
		printf ': >%q\n' "$CASE_DIR/sourced"
		printf 'REPO=%q\n' "$ORIGIN"
		echo 'BRANCH=main'
		printf 'APP_ROOT=%q\n' "$APP_ROOT"
		printf 'NODE_BIN=%q\n' "$CASE_DIR/node/bin"
		echo 'SERVICES="app@1.service|http://stub/app@1.service|2xx app@2.service|http://stub/app@2.service|2xx"'
		echo 'HEALTH_TIMEOUT=2'
		echo 'build() { echo ok > built.txt; }'
		printf '%s\n' "$@"
	} >"$ETC/test.conf"
	chmod 640 "$ETC/test.conf"
}

# Copy deploy.sh into the case dir with test seams patched: fixture conf dir, caller as trusted owner, fault hook.
make_deploy() {
	local src="$ROOT_DIR/deploy.sh" dst="$CASE_DIR/deploy.sh"
	[[ -f "$src" ]] || fail "make_deploy: $src not found"
	# shellcheck disable=SC2016 # $1 and $$ are meant literally in the patched hook
	sed -e "s|^ETC_DIR=/etc/vm-autodeploy\$|ETC_DIR=$ETC|" \
		-e "s|^TRUSTED_UID=0\$|TRUSTED_UID=$TEST_UID|" \
		-e 's|^test_hook() { :; }$|test_hook() { [[ ${DIE_AT:-} == "$1" ]] \&\& kill -9 $$; [[ ${FAIL_AT:-} != "$1" ]]; }|' \
		"$src" >"$dst"
	grep -qx "ETC_DIR=$ETC" "$dst" || fail "make_deploy: ETC_DIR seam not patched"
	grep -qx "TRUSTED_UID=$TEST_UID" "$dst" || fail "make_deploy: TRUSTED_UID seam not patched"
	grep -q 'DIE_AT' "$dst" || fail "make_deploy: test_hook seam not patched"
}

# Create release dir <id> with optional name=content files and point APP_ROOT/current at it.
fake_release() {
	local dir="$APP_ROOT/releases/$1" pair
	shift
	mkdir -p "$dir"
	for pair in "$@"; do printf '%s\n' "${pair#*=}" >"$dir/${pair%%=*}"; done
	ln -sfn "$dir" "$APP_ROOT/current"
}

# ---------- harness self-tests ----------

# Demo cases: only run when named; used by t_self_runner to check pass/fail reporting.
t_demo_pass() { assert_eq 1 1; }
t_demo_fail() { assert_eq 1 2 "deliberate"; }
t_demo_cmdfail() {
	false
	echo "after-false"
}

t_self_fixture() {
	local first second rewritten
	first=$(git -C "$ORIGIN" rev-parse HEAD)
	second=$(origin_commit app.js "v1")
	[[ "$first" != "$second" ]] || fail "commit did not move the tip"
	assert_eq "$(git -C "$ORIGIN" show HEAD:app.js)" "v1"
	rewritten=$(origin_rewrite app.js "v1-rewritten")
	assert_eq "$(git -C "$ORIGIN" rev-parse HEAD)" "$rewritten"
	if git -C "$ORIGIN" merge-base --is-ancestor "$second" "$rewritten"; then fail "rewrite kept old tip as ancestor"; fi
	git -C "$ORIGIN" merge-base --is-ancestor "$first" "$rewritten" || fail "rewrite lost the parent"
	write_conf 'EXTRA=1'
	assert_eq "$(stat -c %a "$ETC/test.conf")" 640
	assert_grep "$ETC/test.conf" '^EXTRA=1$'
	bash -n "$ETC/test.conf"
}

t_self_isolation() {
	[[ "$CASE_DIR" == "$TMP_BASE"/self_isolation.* ]] || fail "case dir $CASE_DIR not under $TMP_BASE"
	assert_eq "$(find "$STUB_STATE" -mindepth 1 ! -name calls.log | wc -l)" 0
	assert_eq "$(wc -c <"$STUB_LOG")" 0
	assert_eq "${PATH%%:*}" "$STUBS_DIR"
	assert_eq "$(git config --get user.name || true)" ""
}

t_self_runner() {
	local nested="$CASE_DIR/nested"
	run env VMAD_TEST_TMP="$nested" "$BASH" "$TEST_FILE" demo_pass
	assert_rc 0
	assert_grep "$OUT" '^ok +demo_pass$'
	assert_grep "$OUT" '^1 passed, 0 failed$'
	assert_no_grep "$OUT" 'self_'
	run env VMAD_TEST_TMP="$nested" "$BASH" "$TEST_FILE" demo_pass demo_fail demo_cmdfail
	assert_rc 1
	assert_grep "$OUT" '^FAIL demo_fail'
	assert_grep "$OUT" 'deliberate'
	assert_grep "$OUT" '^FAIL demo_cmdfail'
	assert_no_grep "$OUT" 'after-false'
	assert_grep "$OUT" '^1 passed, 2 failed$'
	assert_eq "$(find "$nested" -maxdepth 1 -name 'demo_pass.*' | wc -l)" 0
	assert_eq "$(find "$nested" -maxdepth 1 -name 'demo_fail.*' | wc -l)" 1
	run env VMAD_TEST_TMP="$nested" "$BASH" "$TEST_FILE" no_such_case
	assert_rc 1
	assert_grep "$OUT" 'unknown case: no_such_case'
}

t_self_prereq_missing() {
	mkdir -p "$CASE_DIR/broken"
	printf '#!/bin/sh\nexit 1\n' >"$CASE_DIR/broken/flock"
	chmod +x "$CASE_DIR/broken/flock"
	run env PATH="$CASE_DIR/broken:$PATH" VMAD_TEST_TMP="$CASE_DIR/nested" "$BASH" "$TEST_FILE" demo_pass
	assert_rc 77
	assert_grep "$OUT" '^SKIP'
	assert_grep "$OUT" 'flock'
	assert_no_grep "$OUT" 'passed'
}

t_self_stub_sudo() {
	run sudo -n echo hi
	assert_rc 0
	assert_grep "$OUT" '^hi$'
	assert_grep "$STUB_LOG" '^sudo -n echo hi$'
}

t_self_stub_systemctl() {
	fake_release r1
	run sudo -n systemctl restart app@1.service
	assert_rc 0
	assert_eq "$(<"$STUB_STATE/running.app@1.service")" "$APP_ROOT/releases/r1"
	assert_grep "$STUB_LOG" '^systemctl restart app@1\.service$'
	fake_release r2 fail-restart.app@1.service=1
	run systemctl restart app@1.service
	assert_rc 1
	assert_eq "$(<"$STUB_STATE/running.app@1.service")" "$APP_ROOT/releases/r1" "failed restart must not move unit"
	run systemctl restart app@2.service
	assert_rc 0
	touch "$STUB_STATE/systemctl_fail"
	run systemctl restart app@2.service
	assert_rc 1
	rm "$STUB_STATE/systemctl_fail"
	fake_release r1
	printf '1\n0\n' >"$STUB_STATE/systemctl.seq"
	run systemctl restart app@1.service
	assert_rc 1
	run systemctl restart app@1.service
	assert_rc 0
	run systemctl restart app@1.service
	assert_rc 0
}

t_self_stub_curl_health() {
	local health=(curl -s -o /dev/null -w '%{http_code}' -m 5)
	fake_release r1 health.app@2.service=503 health.app@1.service=000
	systemctl restart app@1.service
	systemctl restart app@2.service
	run "${health[@]}" http://stub/app@2.service
	assert_rc 0
	assert_eq "$(<"$OUT")" 503
	run "${health[@]}" http://stub/app@1.service
	assert_rc 7
	assert_eq "$(<"$OUT")" 000
	run "${health[@]}" http://stub/app@3.service
	assert_eq "$(<"$OUT")" 200
	echo 500 >"$STUB_STATE/curl_force"
	run "${health[@]}" http://stub/app@3.service
	assert_eq "$(<"$OUT")" 500
	rm "$STUB_STATE/curl_force"
	echo 404 >"$STUB_STATE/curl.seq"
	run "${health[@]}" http://stub/app@3.service
	assert_eq "$(<"$OUT")" 404
	run "${health[@]}" http://stub/app@3.service
	assert_eq "$(<"$OUT")" 200
	assert_eq "$(grep -c '^curl .*http://stub/' "$STUB_LOG")" 6
}

t_self_stub_curl_alert() {
	local url=https://hooks.example.invalid/T0/fake-token
	run curl -s -m 5 -K - --data-binary '{"text":"[INFO] x"}' <<<"url = \"$url\""
	assert_rc 0
	assert_eq "$(<"$STUB_STATE/alert_url")" "$url"
	assert_grep "$STUB_STATE/alerts" '\[INFO\] x'
	assert_no_grep "$STUB_LOG" 'fake-token'
	echo 6 >"$STUB_STATE/curl_alert.seq"
	run curl -s -m 5 -K - --data-binary '{"text":"y"}' <<<"url = \"$url\""
	assert_rc 6
}

t_self_stub_misc() {
	run mysql --defaults-extra-file=x <<<"SELECT 1;"
	assert_rc 0
	assert_grep "$STUB_STATE/mysql.in" '^SELECT 1;$'
	echo 1 >"$STUB_STATE/mysql.seq"
	run mysql x <<<""
	assert_rc 1
	run mysqldump --single-transaction my_db
	assert_rc 0
	assert_grep "$OUT" 'CREATE TABLE'
	echo 2 >"$STUB_STATE/mysqldump.seq"
	run mysqldump my_db
	assert_rc 2
	assert_no_grep "$OUT" 'CREATE TABLE'
	run npm ci
	assert_rc 0
	assert_grep "$STUB_LOG" '^npm ci$'
	echo 1 >"$STUB_STATE/npm.seq"
	run npm run build
	assert_rc 1
	run logger -t vm-autodeploy -p user.warning hello
	assert_grep "$STUB_STATE/journal.log" 'hello'
	run id -u
	assert_eq "$(<"$OUT")" "$TEST_UID"
	echo 0 >"$STUB_STATE/uid"
	run id -u
	assert_eq "$(<"$OUT")" 0
	run id -un
	assert_rc 0
}

# ---------- phase b helpers ----------

# Run the patched deploy.sh with the given args (project first).
run_deploy() { run "$BASH" "$CASE_DIR/deploy.sh" "$@"; }

# Assert the conf was never sourced (deploy.sh refused before `source`).
assert_not_sourced() { assert_no_file "$CASE_DIR/sourced"; }

# Assert a tick is refused as a conf error matching <regex> when the base conf gets the extra <line>s.
assert_conf_refused() {
	local regex=$1
	shift
	write_conf "$@"
	run_deploy test --tick
	[[ "$RC" == 1 ]] || fail "conf [$*]: expected rc 1, got $RC: $(<"$OUT")"
	grep -qE -- "conf error.*$regex" "$OUT" || fail "conf [$*]: no /conf error.*$regex/ in: $(<"$OUT")"
}

# Assert a tick raises no conf error when the base conf gets the extra <line>s.
assert_conf_ok() {
	write_conf "$@"
	run_deploy test --tick
	if grep -q 'conf error' "$OUT"; then fail "conf [$*] refused: $(<"$OUT")"; fi
	[[ "$RC" != 64 ]] || fail "conf [$*]: usage error: $(<"$OUT")"
}

# Hold state/.lock from a background subshell until release_lock (no child process keeps the fd).
hold_lock() {
	mkdir -p "$APP_ROOT/state"
	mkfifo "$CASE_DIR/release"
	(
		exec 8>"$APP_ROOT/state/.lock"
		flock 8
		: >"$CASE_DIR/locked"
		read -r _ <"$CASE_DIR/release"
	) &
	LOCK_HOLDER=$!
	until [[ -e "$CASE_DIR/locked" ]]; do sleep 0.1; done
}

# Release the lock taken by hold_lock.
release_lock() {
	echo >"$CASE_DIR/release"
	wait "$LOCK_HOLDER"
}

# ---------- phase b: conf loading, sanity checks, lock ----------

t_usage() {
	write_conf
	make_deploy
	run_deploy
	assert_rc 64
	assert_grep "$OUT" 'usage'
	local args
	for args in "test --bogus" "test --db-baseline" "test --tick extra" "test --resume extra" "test --rollback a b"; do
		# shellcheck disable=SC2086 # word splitting intended
		run_deploy $args
		[[ "$RC" == 64 ]] || fail "args [$args]: expected 64, got $RC"
	done
	assert_not_sourced
}

t_root_refused() {
	write_conf
	make_deploy
	echo 0 >"$STUB_STATE/uid"
	run_deploy test --tick
	assert_rc 1
	assert_grep "$OUT" 'root'
	assert_not_sourced
	assert_no_file "$APP_ROOT/state"
}

t_bad_project_name() {
	write_conf
	make_deploy
	local name
	for name in Bad a_b ../x '' 'a b' 'test;id'; do
		run_deploy "$name" --tick
		[[ "$RC" == 64 ]] || fail "name [$name]: expected 64, got $RC"
	done
	assert_not_sourced
}

t_conf_missing() {
	make_deploy
	run_deploy test --tick
	assert_rc 1
	assert_grep "$OUT" 'conf'
}

t_conf_group_writable() {
	write_conf
	make_deploy
	local mode
	for mode in 660 646; do
		chmod "$mode" "$ETC/test.conf"
		run_deploy test --tick
		assert_rc 1
		assert_grep "$OUT" 'writable'
	done
	assert_not_sourced
}

t_conf_ancestor_writable() {
	write_conf
	make_deploy
	chmod 775 "$ETC"
	run_deploy test --tick
	assert_rc 1
	assert_grep "$OUT" "writable.*$ETC|$ETC.*writable"
	chmod 755 "$ETC"
	chmod 770 "$CASE_DIR"
	run_deploy test --tick
	assert_rc 1
	assert_grep "$OUT" 'writable'
	chmod 700 "$CASE_DIR"
	assert_not_sourced
}

t_conf_wrong_owner() {
	write_conf
	make_deploy
	[[ "$(stat -c %u "$ETC/test.conf")" != 0 ]] || fail "fixture conf must not be root-owned for this test"
	sed -i 's/^TRUSTED_UID=.*/TRUSTED_UID=4000000/' "$CASE_DIR/deploy.sh"
	run_deploy test --tick
	assert_rc 1
	assert_grep "$OUT" 'owner'
	assert_not_sourced
}

t_conf_symlink() {
	write_conf
	make_deploy
	mv "$ETC/test.conf" "$ETC/real.conf"
	ln -s "$ETC/real.conf" "$ETC/test.conf"
	run_deploy test --tick
	assert_rc 1
	assert_grep "$OUT" 'symlink'
	assert_not_sourced
}

t_conf_ancestor_symlink() {
	mv "$ETC" "$CASE_DIR/etc-real"
	ln -s etc-real "$ETC"
	write_conf
	make_deploy
	run_deploy test --tick
	assert_rc 1
	assert_grep "$OUT" 'symlink'
	assert_not_sourced
}

t_conf_required_keys() {
	make_deploy
	local key
	for key in REPO BRANCH APP_ROOT SERVICES NODE_BIN; do
		write_conf
		sed -i "/^$key=/d" "$ETC/test.conf"
		run_deploy test --tick
		[[ "$RC" == 1 ]] || fail "without $key: expected rc 1, got $RC"
		assert_grep "$OUT" "conf error.*$key"
	done
	write_conf
	sed -i '/^REPO=/d' "$ETC/test.conf"
	run env REPO="$ORIGIN" "$BASH" "$CASE_DIR/deploy.sh" test --tick
	assert_rc 1
	assert_grep "$OUT" 'conf error.*REPO'
}

t_conf_bad_values() {
	make_deploy
	assert_conf_refused ENABLED 'ENABLED=maybe'
	assert_conf_refused POLL_INTERVAL 'POLL_INTERVAL=abc'
	assert_conf_refused POLL_INTERVAL 'POLL_INTERVAL=010'
	assert_conf_refused KEEP_RELEASES 'KEEP_RELEASES=0'
	assert_conf_refused HEALTH_TIMEOUT 'HEALTH_TIMEOUT=9999999'
	assert_conf_refused STEP_TIMEOUT 'STEP_TIMEOUT=-5'
	assert_conf_refused BRANCH "BRANCH='a..b'"
	assert_conf_refused APP_ROOT 'APP_ROOT=relative/dir'
	assert_conf_refused APP_ROOT 'APP_ROOT=/nonexistent-vmad-test'
	assert_conf_refused NODE_BIN "NODE_BIN=$CASE_DIR/missing"
	assert_conf_refused SERVICES 'SERVICES=""'
	assert_conf_refused SERVICES 'SERVICES="app.service"'
	assert_conf_refused SERVICES 'SERVICES="app.service|http://stub/app.service|3xx"'
	assert_conf_refused SERVICES 'SERVICES="a;b.service|http://stub/x|2xx"'
	assert_conf_refused SERVICES 'SERVICES="app.service|ftp://stub/x|2xx"'
	assert_conf_refused SERVICES 'SERVICES="app.service|http://u:p@stub/x|2xx"'
	assert_conf_refused SERVICES 'SERVICES="app.service|http://stub/x|2xx|extra"'
	assert_conf_ok 'SERVICES="app.service|http://stub/app.service"'
	assert_conf_ok 'SERVICES="app.service|http://stub/app.service|"'
	assert_conf_ok 'SERVICES="app.service|http://stub/app.service|any"'
	assert_conf_ok 'ENABLED=no'
}

t_conf_bad_paths() {
	make_deploy
	assert_conf_refused SHARED_PATHS 'SHARED_PATHS="/etc/x"'
	assert_conf_refused SHARED_PATHS 'SHARED_PATHS="logs a/../b"'
	assert_conf_refused SHARED_PATHS_PRE 'SHARED_PATHS_PRE=".."'
	assert_conf_refused APP_SUBDIR 'APP_SUBDIR=..'
	assert_conf_refused APP_SUBDIR 'APP_SUBDIR="a b"'
	assert_conf_refused WATCH_PATHS "WATCH_PATHS=':(top)x'"
	assert_conf_refused DB_DUMP_DIR 'DB_DUMP_DIR="db x"'
	assert_conf_refused DB_DUMP_FILES 'DB_DUMP_FILES="../x.sql"'
	assert_conf_ok 'SHARED_PATHS="dist/logs dist/config/local.js"' 'SHARED_PATHS_PRE=".env"' \
		'APP_SUBDIR=packages/backend' 'WATCH_PATHS="packages/backend package.json"' 'DB_DUMP_DIR=db/dumps'
}

t_conf_over_budget() {
	make_deploy
	local one='SERVICES="app.service|http://stub/app.service"'
	# one unit: 4*(700+10) + 2*(125+105) + 300 = 3600
	assert_conf_ok "$one" STEP_TIMEOUT=700 HEALTH_TIMEOUT=125
	assert_conf_refused budget "$one" STEP_TIMEOUT=700 HEALTH_TIMEOUT=126
	assert_conf_refused budget STEP_TIMEOUT=3600
}

t_status_readonly() {
	write_conf
	make_deploy
	run_deploy test --status
	assert_rc 0
	assert_grep "$OUT" 'not initialized'
	assert_no_file "$APP_ROOT/state"
	assert_no_file "$APP_ROOT/releases"
	assert_no_file "$APP_ROOT/repo.git"
}

t_init() {
	write_conf
	make_deploy
	run_deploy test --tick
	assert_no_grep "$OUT" 'conf error'
	assert_eq "$(git -C "$APP_ROOT/repo.git" rev-parse --is-bare-repository)" true
	assert_eq "$(stat -c %a "$APP_ROOT/state")" 750
	assert_eq "$(stat -c %a "$APP_ROOT/releases")" 755
	assert_grep "$APP_ROOT/state/lock_owner" '^pid=[0-9]+ since=[0-9]+$'
	chmod 777 "$APP_ROOT/state"
	run_deploy test --tick
	assert_eq "$(stat -c %a "$APP_ROOT/state")" 750
	assert_eq "$(git -C "$APP_ROOT/repo.git" rev-parse --is-bare-repository)" true
}

t_lock_busy() {
	write_conf
	make_deploy
	hold_lock
	run_deploy test --tick
	assert_rc 0
	assert_grep "$OUT" 'busy'
	run_deploy test --deploy
	assert_rc 75
	release_lock
}

t_lock_error() {
	write_conf
	make_deploy
	mkdir -p "$APP_ROOT/state/.lock"
	run_deploy test --tick
	assert_rc 1
	assert_no_grep "$OUT" 'busy'
}

t_lock_owner_reporting() {
	write_conf
	make_deploy
	hold_lock
	echo 'pid=12345 since=1000' >"$APP_ROOT/state/lock_owner"
	run_deploy test --tick
	assert_rc 0
	assert_grep "$OUT" 'stale.*12345'
	# shellcheck disable=SC2016 # literal $(...) proves lock_owner is never evaluated
	printf 'pid=$(touch %s) since=1\n' "$CASE_DIR/pwned" >"$APP_ROOT/state/lock_owner"
	run_deploy test --tick
	assert_rc 0
	assert_grep "$OUT" 'owner unknown'
	assert_no_file "$CASE_DIR/pwned"
	echo 'pid=1 since=99999999999' >"$APP_ROOT/state/lock_owner"
	run_deploy test --tick
	assert_rc 0
	assert_grep "$OUT" 'owner unknown'
	release_lock
}

t_write_state_atomic() {
	write_conf
	make_deploy
	local owner="$APP_ROOT/state/lock_owner" before
	run_deploy test --tick
	before=$(<"$owner")
	run env FAIL_AT=tmp:lock_owner "$BASH" "$CASE_DIR/deploy.sh" test --tick
	assert_rc 1
	assert_eq "$(<"$owner")" "$before" "pre-rename failure must keep the old value"
	assert_file "$owner.tmp"
	run_deploy test --tick
	[[ "$(<"$owner")" != "$before" ]] || fail "normal run did not replace lock_owner"
	assert_no_file "$owner.tmp"
	before=$(<"$owner")
	run env FAIL_AT=write:lock_owner "$BASH" "$CASE_DIR/deploy.sh" test --tick
	assert_rc 1
	[[ "$(<"$owner")" != "$before" ]] || fail "post-rename failure: new value should be in place"
}

# ---------- runner ----------

# Run one case in a fresh bash process (so set -e applies) inside a fresh temp dir; report and count.
run_case() {
	local name=$1 dir rc=0
	dir=$(mktemp -d "$TMP_BASE/$name.XXXX")
	CURRENT_DIR=$dir
	"$BASH" "$TEST_FILE" __case "$name" "$dir" >"$dir/case.log" 2>&1 || rc=$?
	CURRENT_DIR=
	if ((rc == 0)); then
		PASSED=$((PASSED + 1))
		chmod -R u+w "$dir"
		rm -rf "$dir"
		printf 'ok   %s\n' "$name"
	else
		FAILED=$((FAILED + 1))
		printf 'FAIL %s (kept %s)\n' "$name" "$dir"
		tail -n 20 "$dir/case.log" | sed 's/^/     /'
	fi
}

# On Ctrl-C, remove the in-flight case dir and stop.
on_interrupt() {
	[[ -n "$CURRENT_DIR" ]] && rm -rf "$CURRENT_DIR"
	echo "interrupted"
	exit 130
}

# Pick cases (args or all non-demo t_* functions), run them, print the summary.
main() {
	local missing name names=()
	missing=$(missing_prereqs)
	if [[ -n "$missing" ]]; then
		printf 'SKIP: missing prerequisites (stock on Ubuntu 24.04):\n%s\n' "$missing"
		exit 77
	fi
	if (($#)); then
		names=("$@")
	else
		mapfile -t names < <(declare -F | awk '$3 ~ /^t_/ && $3 !~ /^t_demo_/ { print substr($3, 3) }')
	fi
	for name in "${names[@]}"; do
		declare -F "t_$name" >/dev/null || {
			echo "unknown case: $name"
			exit 1
		}
	done
	mkdir -p "$TMP_BASE"
	chmod go-w "$TMP_BASE"
	trap on_interrupt INT TERM
	for name in "${names[@]}"; do run_case "$name"; done
	printf '\n%d passed, %d failed\n' "$PASSED" "$FAILED"
	((FAILED == 0))
}

if [[ "${1:-}" == __case ]]; then
	setup_case "$3"
	cd "$CASE_DIR"
	"t_$2"
	exit 0
fi
main "$@"
