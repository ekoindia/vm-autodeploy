#!/usr/bin/env bash
# vm-autodeploy test suite: assert-based, stubs on PATH, temp git repos, no framework.
# Usage: bash test/test.sh [case...]   (case = test function name without the t_ prefix)
# Exit: 0 all passed; 1 any failure or unknown case; 77 prerequisites missing (nothing ran).
# Tests write literal shell code into confs and fakes, so single-quoted $vars are intended throughout.
# shellcheck disable=SC2016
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
	for stub in sudo systemctl curl mysql mysqldump npm logger id ssh useradd getent chown stat journalctl; do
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

# Hold state/.lock from a background subshell until release_lock (no child process keeps the fd), or for at most
# HOLD_LOCK_TIMEOUT seconds (default 60), so a case that dies before release_lock can't leave it blocked forever.
# The FIFO is opened read-write on both ends: opening never blocks, and the read times out.
hold_lock() {
	mkdir -p "$APP_ROOT/state"
	mkfifo "$CASE_DIR/release"
	(
		exec 8>"$APP_ROOT/state/.lock"
		flock 8
		exec 7<>"$CASE_DIR/release"
		: >"$CASE_DIR/locked"
		read -r -t "${HOLD_LOCK_TIMEOUT:-60}" _ <&7 || true
	) &
	LOCK_HOLDER=$!
	until [[ -e "$CASE_DIR/locked" ]]; do sleep 0.1; done
}

# Release the lock taken by hold_lock.
release_lock() {
	echo 1<>"$CASE_DIR/release" # read-write open: never blocks, even if the holder already timed out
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
	for args in "test --bogus" "test --db-baseline" "test --db-baseline xyz" "test --db-baseline 0123ab" "test --import-db extra" "test --tick extra" "test --resume extra" "test --rollback a b"; do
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

# A lock holder whose case never releases it (an assertion failed or the run was killed) gives up instead of
# blocking forever on the FIFO and keeping the lock.
t_hold_lock_times_out() {
	local end=$((SECONDS + 10))
	HOLD_LOCK_TIMEOUT=1 hold_lock
	while kill -0 "$LOCK_HOLDER" 2>/dev/null; do
		((SECONDS < end)) || { kill "$LOCK_HOLDER"; fail "lock holder still alive after its timeout"; }
		sleep 0.2
	done
	flock -n "$APP_ROOT/state/.lock" true || fail "lock still held"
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

# ---------- phase c helpers ----------

# Print origin's current tip sha.
origin_tip() { git -C "$ORIGIN" rev-parse HEAD; }

# Print the sha of refs/heads/<branch> in the deploy repo, or nothing if absent.
repo_ref() { git -C "$APP_ROOT/repo.git" rev-parse --verify --quiet "refs/heads/$1" 2>/dev/null || true; }

# Seed a deployed release for <sha> (releases/<id>/.release + state/deployed); print the id.
seed_deployed() {
	local sha=$1 id="${1:0:12}-20260101T000000-abcd"
	mkdir -p "$APP_ROOT/releases/$id" "$APP_ROOT/state"
	printf 'sha=%s\nid=%s\nbuilt_at=20260101T000000Z\n' "$sha" "$id" >"$APP_ROOT/releases/$id/.release"
	printf '%s\n' "$id" >"$APP_ROOT/state/deployed"
	printf '%s\n' "$id"
}

# Assert state/last_poll holds an epoch no older than <since>.
assert_polled_since() {
	local value
	value=$(cat "$APP_ROOT/state/last_poll" 2>/dev/null || true)
	if [[ "$value" =~ ^[0-9]+$ ]] && ((value >= $1)); then return 0; fi
	fail "last_poll [$value] not stamped since $1"
}

# ---------- phase c: tick gate, fetch, decide ----------

t_first_tick_fetches() {
	write_conf
	make_deploy
	local tip start
	tip=$(origin_tip)
	start=$(date +%s)
	run_deploy test --tick
	assert_eq "$(repo_ref main)" "$tip"
	assert_grep "$OUT" "^decide: deploy ${tip:0:12} \(first deploy\)$"
	assert_polled_since "$start"
}

t_tick_interval() {
	write_conf POLL_INTERVAL=300
	make_deploy
	mkdir -p "$APP_ROOT/state"
	local now
	now=$(date +%s)
	echo "$now" >"$APP_ROOT/state/last_poll"
	run_deploy test --tick
	assert_rc 0
	assert_eq "$(repo_ref main)" ""
	assert_eq "$(<"$APP_ROOT/state/last_poll")" "$now"
	echo "$((now - 300 + 30))" >"$APP_ROOT/state/last_poll"
	run_deploy test --tick
	assert_rc 0
	assert_eq "$(repo_ref main)" ""
	echo "$((now - 300))" >"$APP_ROOT/state/last_poll"
	run_deploy test --tick
	assert_eq "$(repo_ref main)" "$(origin_tip)"
	assert_polled_since "$now"
}

t_last_poll_parsing() {
	write_conf
	make_deploy
	mkdir -p "$APP_ROOT/state"
	local now value
	now=$(date +%s)
	for value in 000000000008 abc 99999999999 "$(printf '%0600d' 0)"; do
		printf '%s\n' "$value" >"$APP_ROOT/state/last_poll"
		run_deploy test --tick
		assert_polled_since "$now"
	done
}

t_tick_disabled() {
	write_conf ENABLED=no
	make_deploy
	run_deploy test --tick
	assert_rc 0
	assert_eq "$(repo_ref main)" ""
	assert_no_file "$APP_ROOT/state/last_poll"
	run_deploy test --deploy
	assert_eq "$(repo_ref main)" "$(origin_tip)"
	assert_grep "$OUT" '^decide: deploy'
}

t_manual_deploy_resets_interval() {
	write_conf
	make_deploy
	run_deploy test --deploy
	assert_grep "$OUT" '^decide: deploy'
	run_deploy test --tick
	assert_rc 0
	assert_no_grep "$OUT" 'decide:'
}

t_noop_tick() {
	write_conf
	make_deploy
	local start
	seed_deployed "$(origin_tip)" >/dev/null
	start=$(date +%s)
	run_deploy test --tick
	assert_rc 0
	assert_grep "$OUT" '^decide: skip \(up to date'
	assert_polled_since "$start"
}

t_rejected() {
	write_conf
	make_deploy
	local first second
	first=$(origin_tip)
	second=$(origin_commit app.js v1)
	seed_deployed "$first" >/dev/null
	echo "$second" >"$APP_ROOT/state/rejected"
	run_deploy test --deploy
	assert_rc 0
	assert_grep "$OUT" "^decide: skip \(${second:0:12} was rejected\)"
	run_deploy test --force
	assert_grep "$OUT" "^decide: deploy ${second:0:12} \(forced\)"
	local third
	third=$(origin_commit app.js v3)
	echo garbage >"$APP_ROOT/state/rejected"
	run_deploy test --deploy
	assert_grep "$OUT" 'WARN ignoring invalid state/rejected'
	assert_grep "$OUT" "^decide: deploy ${third:0:12}"
}

t_force_live_sha() {
	write_conf
	make_deploy
	local tip
	tip=$(origin_tip)
	seed_deployed "$tip" >/dev/null
	run_deploy test --force
	assert_grep "$OUT" "^decide: deploy ${tip:0:12} \(forced\)"
}

t_watch_paths() {
	write_conf 'WATCH_PATHS="src package.json"'
	make_deploy
	local base id related
	base=$(origin_commit src/a.js 1)
	id=$(seed_deployed "$base")
	origin_commit docs/x.md 1 >/dev/null
	run_deploy test --deploy
	assert_rc 0
	assert_grep "$OUT" '^decide: skip \(no changes under WATCH_PATHS'
	assert_eq "$(<"$APP_ROOT/state/deployed")" "$id"
	related=$(origin_commit src/b.js 1)
	run_deploy test --deploy
	assert_grep "$OUT" "^decide: deploy ${related:0:12} \(new commit\)"
}

t_watch_diff_error() {
	write_conf 'WATCH_PATHS="src"'
	make_deploy
	local tip missing
	tip=$(origin_commit src/a.js 1)
	missing="${tip:0:12}0000000000000000000000000000"
	seed_deployed "$missing" >/dev/null
	run_deploy test --deploy
	assert_grep "$OUT" 'WARN watch diff failed'
	assert_grep "$OUT" "^decide: deploy ${tip:0:12}"
	(($(grep -n 'watch diff failed' "$OUT" | cut -d: -f1) < $(grep -n '^decide:' "$OUT" | cut -d: -f1))) ||
		fail "fallback warning must precede the decision"
}

t_force_push() {
	write_conf
	make_deploy
	local old rewritten
	old=$(origin_commit app.js v1)
	seed_deployed "$old" >/dev/null
	rewritten=$(origin_rewrite app.js v1-rewritten)
	run_deploy test --deploy
	assert_eq "$(repo_ref main)" "$rewritten"
	assert_grep "$OUT" "^decide: deploy ${rewritten:0:12}"
}

t_branch_with_slash() {
	git -C "$ORIGIN" checkout -q -b release/v1
	local tip
	tip=$(origin_commit app.js r1)
	write_conf BRANCH=release/v1
	make_deploy
	run_deploy test --deploy
	assert_eq "$(repo_ref release/v1)" "$tip"
	assert_grep "$OUT" "^decide: deploy ${tip:0:12}"
}

t_stale_ref_after_fetch_failure() {
	git -C "$ORIGIN" checkout -q -b feature
	origin_commit f.txt 1 >/dev/null
	write_conf BRANCH=feature
	make_deploy
	run_deploy test --deploy
	assert_grep "$OUT" '^decide: deploy'
	git -C "$ORIGIN" checkout -q main
	git -C "$ORIGIN" branch -q -D feature
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'fetch failed'
	assert_no_grep "$OUT" 'decide:'
}

t_hold_blocks() {
	write_conf
	make_deploy
	mkdir -p "$APP_ROOT/state"
	printf 'bad release\r\033[2Kdecide: deploy fake\nsecond line\n' >"$APP_ROOT/state/HOLD"
	local mode
	for mode in --tick --deploy --force; do
		run_deploy test "$mode"
		assert_rc 0
		assert_grep "$OUT" 'held: bad release'
		assert_no_grep "$OUT" '^decide:'
		assert_no_grep "$OUT" 'second line'
		if grep -q $'[\r\033]' "$OUT"; then fail "$mode: control chars from HOLD reached the log"; fi
	done
	assert_eq "$(repo_ref main)" ""
	assert_no_file "$APP_ROOT/state/last_poll"
}

t_fetch_missing_branch() {
	write_conf BRANCH=nope
	make_deploy
	run_deploy test --tick
	assert_rc 1
	assert_grep "$OUT" 'fetch failed'
	assert_file "$APP_ROOT/state/last_poll"
	run_deploy test --tick
	assert_rc 0
	assert_no_grep "$OUT" 'fetch failed'
}

t_fetch_ssh_timeout() {
	write_conf 'REPO=ssh://git@stub.invalid/x.git' STEP_TIMEOUT=1
	make_deploy
	echo 29.123 >"$STUB_STATE/ssh_sleep"
	local start
	start=$(date +%s)
	run_deploy test --deploy
	assert_rc 1
	(($(date +%s) - start < 15)) || fail "fetch was not cut off by STEP_TIMEOUT"
	assert_grep "$OUT" 'fetch failed \(rc (124|137)\)'
	assert_grep "$STUB_LOG" "^ssh .*-i $ETC/keys/test( |$)"
	assert_grep "$STUB_LOG" '^ssh .*-o IdentitiesOnly=yes'
	assert_grep "$STUB_LOG" "^ssh .*-o UserKnownHostsFile=$ETC/known_hosts( |$)"
	assert_grep "$STUB_LOG" '^ssh .*-o StrictHostKeyChecking=yes'
	assert_grep "$STUB_LOG" '^ssh .*-o BatchMode=yes'
	sleep 1
	if pgrep -f 'sleep 29\.123' >/dev/null; then fail "stray ssh/sleep survived the timeout"; fi
}

t_last_poll_stamped_at_completion() {
	write_conf 'REPO=ssh://git@stub.invalid/x.git' STEP_TIMEOUT=30
	make_deploy
	echo 3 >"$STUB_STATE/ssh_sleep"
	local start
	start=$(date +%s)
	run_deploy test --deploy
	assert_rc 1
	assert_polled_since $((start + 3))
}

t_corrupt_state() {
	write_conf
	make_deploy
	local tip id release
	tip=$(origin_tip)
	id=$(seed_deployed "$tip")
	release="$APP_ROOT/releases/$id/.release"
	expect_corrupt() {
		run_deploy test --deploy
		[[ "$RC" == 1 ]] || fail "$1: expected rc 1, got $RC: $(<"$OUT")"
		grep -qE 'corrupt state|cannot read' "$OUT" || fail "$1: not reported as corrupt: $(<"$OUT")"
		assert_no_grep "$OUT" '^decide:'
	}
	local good_deployed good_release
	good_deployed=$(<"$APP_ROOT/state/deployed")
	good_release=$(<"$release")
	printf 'garbage\n' >"$APP_ROOT/state/deployed" && expect_corrupt garbage
	printf '%s\n\n' "$id" >"$APP_ROOT/state/deployed" && expect_corrupt "blank line"
	printf '%s' "$id" >"$APP_ROOT/state/deployed" && expect_corrupt "no newline"
	printf '%s\nextra\n' "$id" >"$APP_ROOT/state/deployed" && expect_corrupt "extra line"
	printf '%s\0\n' "$id" >"$APP_ROOT/state/deployed" && expect_corrupt NUL
	# shellcheck disable=SC2016 # literal $(...) proves state is never evaluated
	printf '$(touch %s)\n' "$CASE_DIR/pwned" >"$APP_ROOT/state/deployed" && expect_corrupt literal
	assert_no_file "$CASE_DIR/pwned"
	printf '%0600d\n' 0 >"$APP_ROOT/state/deployed" && expect_corrupt oversized
	printf 'aaaaaaaaaaaa-20260101T000000-abcd\n' >"$APP_ROOT/state/deployed" && expect_corrupt "missing release"
	printf '%s\n' "$good_deployed" >"$APP_ROOT/state/deployed"
	printf 'sha=%s\n%s\n' "$tip" "$good_release" >"$release" && expect_corrupt "duplicate sha"
	printf 'sha=%s\nid=other\nbuilt_at=20260101T000000Z\n' "$tip" >"$release" && expect_corrupt "id mismatch"
	printf 'sha=%s\nid=%s\nbuilt_at=20260101T000000Z\n' "$(printf '%040d' 0)" "$id" >"$release" && expect_corrupt "prefix mismatch"
	printf '%s\n' "$good_release" >"$release"
	chmod 000 "$APP_ROOT/state/deployed" && expect_corrupt unreadable
	chmod 600 "$APP_ROOT/state/deployed"
	run_deploy test --deploy
	assert_rc 0
	assert_grep "$OUT" '^decide: skip \(up to date'
}

t_last_poll_write_failure() {
	write_conf
	make_deploy
	seed_deployed "$(origin_tip)" >/dev/null
	local point
	for point in tmp:last_poll write:last_poll; do
		run env FAIL_AT="$point" "$BASH" "$CASE_DIR/deploy.sh" test --deploy
		assert_rc 1
		assert_grep "$OUT" 'could not record last_poll'
	done
	write_conf BRANCH=nope
	run env FAIL_AT=tmp:last_poll "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 1
	assert_grep "$OUT" 'fetch failed'
	assert_grep "$OUT" 'could not record last_poll'
}

t_repo_allowlist() {
	make_deploy
	assert_conf_refused REPO 'REPO=https://u:t@host.invalid/x.git'
	assert_conf_refused REPO 'REPO=https://host.invalid/x.git?token=SECRET123'
	assert_no_grep "$OUT" 'SECRET123'
	assert_conf_refused REPO 'REPO=ssh://u:p@host.invalid/x'
	assert_conf_refused REPO "REPO='ext::sh -c x'"
	assert_conf_refused REPO 'REPO=-oProxyCommand=x'
	assert_conf_refused REPO 'REPO=http://host.invalid/x.git'
	assert_conf_ok 'REPO=git@github.com:o/r.git'
	assert_conf_ok 'REPO=ssh://git@ssh.github.com:443/o/r.git'
}

# ---------- phase d helpers ----------

# Print published release dirs (no dot dirs) under releases/, one per line, sorted.
release_dirs() { find "$APP_ROOT/releases" -mindepth 1 -maxdepth 1 ! -name '.*' -printf '%f\n' 2>/dev/null | sort; }

# Print staging dirs left under releases/.
staging_dirs() { find "$APP_ROOT/releases" -mindepth 1 -maxdepth 1 -name '.staging-*' -printf '%f\n' 2>/dev/null; }

# Print the only published release id; fail unless there is exactly one.
the_release() {
	local ids
	ids=$(release_dirs)
	[[ -n "$ids" && "$(wc -l <<<"$ids")" == 1 ]] || fail "expected one release, got: [$ids]"
	printf '%s\n' "$ids"
}

# Assert no live process matches <pattern> (with a short grace period).
assert_no_proc() {
	for _ in {1..10}; do
		pgrep -f "$1" >/dev/null || return 0
		sleep 0.3
	done
	fail "process still running: $1"
}

# Print the new= id recorded in state/journal.
journal_new() { sed -n 's/.* new=\([^ ]*\) .*/\1/p' "$APP_ROOT/state/journal"; }

# Commit the current origin worktree state with message <msg>; print the sha.
origin_commit_all() {
	git -C "$ORIGIN" add -A
	git -C "$ORIGIN" commit -q -m "$1"
	git -C "$ORIGIN" rev-parse HEAD
}

# ---------- phase d: build into staging ----------

t_build_ok() {
	write_conf
	make_deploy
	local tip id
	tip=$(origin_tip)
	run_deploy test --deploy
	assert_rc 0
	id=$(the_release)
	[[ "$id" =~ ^${tip:0:12}-[0-9]{8}T[0-9]{6}-[0-9a-f]{4}$ ]] || fail "bad release id $id"
	assert_grep "$OUT" "^built $id$"
	assert_eq "$(<"$APP_ROOT/releases/$id/built.txt")" ok
	assert_grep "$APP_ROOT/releases/$id/README.md" fixture
	assert_eq "$(<"$APP_ROOT/releases/$id/.release")" \
		"$(printf 'sha=%s\nid=%s\nbuilt_at=%sZ' "$tip" "$id" "$(cut -d- -f2 <<<"$id")")"
	assert_eq "$(staging_dirs)" ""
	assert_grep "$APP_ROOT/state/journal" ' phase=done '
	assert_eq "$(<"$APP_ROOT/state/deployed")" "$id"
}

t_build_journal() {
	write_conf 'build() { cp "$STATE_DIR/journal" "$APP_ROOT/../journal.during"; }'
	make_deploy
	run_deploy test --deploy
	local id
	id=$(the_release)
	assert_grep "$CASE_DIR/journal.during" "^op=deploy phase=building old=- new=$id unit=- hook=no ts=[0-9]+$"
}

t_build_failure() {
	write_conf 'build() { echo attempt >> "$APP_ROOT/../attempts"; exit 3; }'
	make_deploy
	local first id
	first=$(origin_tip)
	origin_commit app.js v1 >/dev/null
	id=$(seed_deployed "$first")
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'build of [0-9a-f]{12} failed'
	assert_eq "$(release_dirs)" "$id"
	assert_eq "$(staging_dirs)" ""
	assert_no_file "$APP_ROOT/state/rejected"
	assert_eq "$(<"$APP_ROOT/state/deployed")" "$id"
	assert_grep "$STUB_STATE/journal.log" '\[WARN\] .* test: build of'
	run_deploy test --deploy
	assert_rc 1
	assert_eq "$(wc -l <"$CASE_DIR/attempts")" 2
}

t_build_alert_throttled() {
	write_conf 'build() { exit 3; }'
	make_deploy
	run_deploy test --deploy
	run_deploy test --deploy
	assert_eq "$(grep -c '\[WARN\].*build of' "$STUB_STATE/journal.log")" 1
	assert_file "$APP_ROOT/state/alerted_build_at"
	write_conf BRANCH=nope
	run_deploy test --deploy
	run_deploy test --deploy
	assert_eq "$(grep -c '\[WARN\].*fetch failed' "$STUB_STATE/journal.log")" 1
	assert_file "$APP_ROOT/state/alerted_fetch_at"
}

t_build_default_npm() {
	origin_commit packages/backend/package.json '{}' >/dev/null
	write_conf 'APP_SUBDIR=packages/backend' 'unset -f build'
	make_deploy
	run_deploy test --deploy
	assert_grep "$OUT" '^built '
	assert_eq "$(grep '^npm ' "$STUB_LOG")" "$(printf 'npm ci\nnpm run build --if-present')"
	assert_grep "$STUB_STATE/npm.cwd" '/releases/\.staging-[^/]+/packages/backend$'
}

t_build_env() {
	local first new old_id id
	first=$(origin_tip)
	new=$(origin_commit app.js v2)
	write_conf 'build() { env > "$APP_ROOT/../env.txt"; }'
	make_deploy
	old_id=$(seed_deployed "$first")
	run_deploy test --deploy
	id=$(release_dirs | grep -v "^$old_id$")
	local env="$CASE_DIR/env.txt"
	assert_grep "$env" "^PATH=$CASE_DIR/node/bin:"
	assert_grep "$env" '^PROJECT=test$'
	assert_grep "$env" "^APP_ROOT=$APP_ROOT$"
	assert_grep "$env" "^STATE_DIR=$APP_ROOT/state$"
	assert_grep "$env" "^RELEASE_DIR=$APP_ROOT/releases/\.staging-$id$"
	assert_grep "$env" "^NEW_SHA=$new$"
	assert_grep "$env" "^NEW_ID=$id$"
	assert_grep "$env" "^OLD_SHA=$first$"
	assert_grep "$env" "^OLD_ID=$old_id$"
}

t_build_timeout() {
	write_conf STEP_TIMEOUT=1 'build() { sleep 29.456; }'
	make_deploy
	local start
	start=$(date +%s)
	run_deploy test --deploy
	assert_rc 1
	(($(date +%s) - start < 20)) || fail "build not cut off by STEP_TIMEOUT"
	assert_grep "$OUT" 'rc 124'
	assert_no_proc 'sleep 29\.456'
	assert_eq "$(release_dirs)$(staging_dirs)" ""
}

t_build_ignores_term() {
	write_conf STEP_TIMEOUT=1 "build() { trap '' TERM; sleep 29.567; }"
	make_deploy
	local start
	start=$(date +%s)
	run_deploy test --deploy
	assert_rc 1
	(($(date +%s) - start < 25)) || fail "TERM-ignoring build not killed"
	assert_grep "$OUT" 'rc 137'
	assert_no_proc 'sleep 29\.567'
}

t_build_background_child_reaped() {
	write_conf 'build() { sleep 29.678 & echo ok > built.txt; }'
	make_deploy
	run_deploy test --deploy
	assert_grep "$OUT" '^built '
	assert_no_proc 'sleep 29\.678'
	run_deploy test --deploy
	[[ "$RC" != 75 ]] || fail "lock still held after the build finished"
	assert_no_grep "$OUT" 'busy'
}

t_build_background_child_timeout() {
	write_conf STEP_TIMEOUT=1 'build() { sleep 29.711 & sleep 30; }'
	make_deploy
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'rc 124'
	assert_no_proc 'sleep 29\.711'
}

t_build_parent_killed() {
	write_conf STEP_TIMEOUT=60 "$(printf 'build() { if [[ -e %q ]]; then echo ok > built.txt; return; fi; sleep 4.2 & echo "password=hunter2"; : > %q; sleep 12; }' \
		"$CASE_DIR/second" "$CASE_DIR/building")"
	make_deploy
	"$BASH" "$CASE_DIR/deploy.sh" test --deploy >"$CASE_DIR/first.out" 2>&1 &
	local pid=$!
	for _ in {1..100}; do
		[[ -e "$CASE_DIR/building" ]] && break
		sleep 0.1
	done
	assert_file "$CASE_DIR/building"
	kill -9 "$pid"
	wait "$pid" 2>/dev/null || true
	run_deploy test --deploy
	assert_rc 75
	compgen -G "$APP_ROOT/state/step.*" >/dev/null || fail "expected the dead run's raw log to still exist"
	for _ in {1..60}; do
		flock -n "$APP_ROOT/state/.lock" true && break
		sleep 0.5
	done
	touch "$CASE_DIR/second"
	run_deploy test --deploy
	assert_grep "$OUT" 'recovering interrupted build'
	assert_grep "$OUT" '^built '
	assert_no_grep "$OUT" 'hunter2'
	if compgen -G "$APP_ROOT/state/step.*" >/dev/null; then fail "raw step log not removed"; fi
	assert_eq "$(staging_dirs)" ""
	the_release >/dev/null
}

t_build_recovery_points() {
	write_conf
	make_deploy
	local point interrupted
	for point in 'write:journal#1' build:extracted build:renamed build:synced; do
		run env DIE_AT="$point" "$BASH" "$CASE_DIR/deploy.sh" test --force
		[[ "$RC" == 137 ]] || fail "$point: expected kill (137), got $RC: $(<"$OUT")"
		assert_grep "$APP_ROOT/state/journal" ' phase=building '
		interrupted=$(journal_new)
		run_deploy test --force
		assert_grep "$OUT" "recovering interrupted build $interrupted"
		assert_no_file "$APP_ROOT/releases/$interrupted"
		assert_no_file "$APP_ROOT/releases/.staging-$interrupted"
		assert_grep "$OUT" '^built '
		assert_grep "$APP_ROOT/state/journal" ' phase=done '
		run_deploy test --force
		assert_no_grep "$OUT" 'recovering'
	done
}

t_build_write_failures() {
	write_conf 'build() { exit 3; }'
	make_deploy
	run env FAIL_AT='tmp:journal#2' "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 1
	assert_grep "$APP_ROOT/state/journal" ' phase=building '
	assert_eq "$(staging_dirs)" ""
	run_deploy test --deploy
	assert_grep "$OUT" 'recovering interrupted build'
	assert_grep "$APP_ROOT/state/journal" ' phase=done '
	run env FAIL_AT='write:journal#2' "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 1
	assert_grep "$APP_ROOT/state/journal" ' phase=done '
	assert_eq "$(release_dirs)$(staging_dirs)" ""
	run_deploy test --deploy
	assert_no_grep "$OUT" 'recovering'
}

t_corrupt_journal() {
	write_conf
	make_deploy
	mkdir -p "$APP_ROOT/state" "$APP_ROOT/releases/aaaaaaaaaaaa-20260101T000000-abcd"
	local line
	for line in garbage 'op=deploy phase=building old=- new=../../x unit=- hook=no ts=1' \
		'op=deploy phase=building old=- new=- unit=- hook=no ts=1'; do
		printf '%s\n' "$line" >"$APP_ROOT/state/journal"
		run_deploy test --deploy
		assert_rc 1
		assert_grep "$OUT" 'corrupt state: journal'
	done
	printf 'op=deploy phase=building old=- new=aaaaaaaaaaaa-20260101T000000-abcd unit=- hook=no ts=1\n' >"$APP_ROOT/state/journal"
	echo garbage >"$APP_ROOT/state/deployed"
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'corrupt state'
	assert_file "$APP_ROOT/releases/aaaaaaaaaaaa-20260101T000000-abcd"
}

t_build_masks_secrets() {
	write_conf 'build() { echo "password=hunter2 Token : abc123 api_key=\"k3y\" https://u:p@ss@host.invalid/x"; sleep 1; echo "PASSWD=zz9" >&2; exit 1; }'
	make_deploy
	run_deploy test --deploy
	assert_rc 1
	local secret
	for secret in hunter2 abc123 k3y 'p@ss' zz9; do assert_no_grep "$OUT" "$secret"; done
	assert_grep "$OUT" 'password=\*\*\*'
	assert_grep "$OUT" 'https://\*\*\*@host.invalid/x'
	assert_grep "$OUT" 'PASSWD=\*\*\*'
	(($(grep -n 'PASSWD=' "$OUT" | cut -d: -f1) < $(grep -n 'build of .* failed' "$OUT" | cut -d: -f1))) ||
		fail "delayed build output must appear before the failure line"
	run env FAIL_AT=step:mask "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 1
	assert_no_grep "$OUT" 'password='
	assert_grep "$OUT" 'output suppressed'
}

t_refuse_submodule_lfs() {
	write_conf
	make_deploy
	refused() {
		local tip
		tip=$(origin_tip)
		run_deploy test --deploy
		if [[ "$RC" != 1 ]] || ! grep -q "refusing ${tip:0:12}" "$OUT"; then fail "$1: not refused: $(<"$OUT")"; fi
		assert_eq "$(<"$APP_ROOT/state/rejected")" "$tip"
		assert_eq "$(release_dirs)$(staging_dirs)" ""
	}
	origin_commit .gitmodules '[submodule "x"]' >/dev/null
	refused gitmodules
	assert_eq "$(grep -c '\[CRIT\].*refusing' "$STUB_STATE/journal.log")" 1
	run_deploy test --deploy
	assert_rc 0
	assert_grep "$OUT" 'was rejected'
	assert_eq "$(grep -c '\[CRIT\].*refusing' "$STUB_STATE/journal.log")" 1
	git -C "$ORIGIN" rm -q .gitmodules
	git -C "$ORIGIN" update-index --add --cacheinfo "160000,$(origin_tip),sub"
	git -C "$ORIGIN" commit -q -m gitlink
	refused gitlink
	git -C "$ORIGIN" rm -q --cached sub
	local weird=$'we\tird\ndir'
	mkdir -p "$ORIGIN/$weird"
	printf '*.bin   filter=lfs  -text\n' >"$ORIGIN/$weird/.gitattributes"
	origin_commit_all lfs-nested >/dev/null
	refused "nested lfs"
	rm -rf "${ORIGIN:?}/$weird"
	local attrs
	for attrs in '[attr]big filter=lfs\n*.bin big\n' '"a b.bin" filter=lfs\n' '*.bin filter=lfs\r\n' '*.bin FILTER=LFS\n'; do
		printf '%b' "$attrs" >"$ORIGIN/.gitattributes"
		origin_commit_all "attrs $attrs" >/dev/null
		refused "attrs $attrs"
	done
	printf '.gitmodules export-ignore\n' >"$ORIGIN/.gitattributes"
	echo '[submodule "y"]' >"$ORIGIN/.gitmodules"
	origin_commit_all export-ignore >/dev/null
	refused export-ignore
	rm "$ORIGIN/.gitmodules"
	printf '# filter=lfs\n*.bin -filter\n' >"$ORIGIN/.gitattributes"
	origin_commit_all allowed >/dev/null
	run_deploy test --deploy
	assert_grep "$OUT" '^built '
}

t_shared_paths() {
	mkdir -p "$APP_ROOT/shared/dist/logs" "$APP_ROOT/shared/dist/config"
	echo env >"$APP_ROOT/shared/.env"
	echo cfg >"$APP_ROOT/shared/dist/config/local.js"
	write_conf 'SHARED_PATHS_PRE=.env' 'SHARED_PATHS="dist/logs dist/config/local.js"' \
		'build() { [[ -L .env ]] || exit 9; rm -rf dist; mkdir -p dist/logs; echo built > dist/app.js; }'
	make_deploy
	run_deploy test --deploy
	assert_grep "$OUT" '^built '
	local id path
	id=$(the_release)
	for path in .env dist/logs dist/config/local.js; do
		[[ -L "$APP_ROOT/releases/$id/$path" ]] || fail "$path is not a symlink"
		assert_eq "$(readlink "$APP_ROOT/releases/$id/$path")" "$APP_ROOT/shared/$path"
	done
	assert_eq "$(<"$APP_ROOT/releases/$id/dist/app.js")" built
}

t_shared_missing_source() {
	write_conf 'SHARED_PATHS=logs'
	make_deploy
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'shared path logs'
	assert_eq "$(release_dirs)$(staging_dirs)" ""
}

t_shared_escape() {
	local outside="$CASE_DIR/outside"
	mkdir -p "$outside" "$APP_ROOT/shared/dist/logs" "$APP_ROOT/shared/logs" "$APP_ROOT/shared/dangling"
	echo keep >"$outside/sentinel"
	ln -s "$outside" "$ORIGIN/dist"
	origin_commit_all dist-escape >/dev/null
	write_conf 'SHARED_PATHS=dist/logs'
	make_deploy
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'escapes'
	assert_no_file "$outside/logs"
	rm "$ORIGIN/dist"
	ln -s "$outside/sentinel" "$ORIGIN/logs"
	ln -s /nonexistent-vmad-target "$ORIGIN/dangling"
	origin_commit_all final-symlinks >/dev/null
	write_conf 'SHARED_PATHS="logs dangling"'
	run_deploy test --deploy
	assert_grep "$OUT" '^built '
	local id
	id=$(the_release)
	assert_eq "$(readlink "$APP_ROOT/releases/$id/logs")" "$APP_ROOT/shared/logs"
	assert_eq "$(readlink "$APP_ROOT/releases/$id/dangling")" "$APP_ROOT/shared/dangling"
	assert_eq "$(<"$outside/sentinel")" keep
	write_conf 'SHARED_PATHS="dist dist/logs"'
	run_deploy test --force
	assert_rc 1
	assert_grep "$OUT" 'escapes'
	rm -rf "$APP_ROOT/shared/logs"
	ln -s "$outside" "$APP_ROOT/shared/logs"
	write_conf 'SHARED_PATHS=logs'
	run_deploy test --force
	assert_rc 1
	assert_grep "$OUT" 'outside shared'
	assert_eq "$(ls -A "$outside")" sentinel
}

t_app_subdir_escape() {
	mkdir -p "$CASE_DIR/outside"
	ln -s "$CASE_DIR/outside" "$ORIGIN/pkg"
	origin_commit_all pkg-escape >/dev/null
	write_conf 'APP_SUBDIR=pkg' 'build() { touch "$APP_ROOT/../ran"; }'
	make_deploy
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'APP_SUBDIR'
	assert_no_file "$CASE_DIR/ran"
	write_conf 'APP_SUBDIR=nope'
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'APP_SUBDIR'
}

t_app_root_symlink() {
	ln -s "$APP_ROOT" "$CASE_DIR/app-link"
	mkdir -p "$APP_ROOT/shared/logs"
	write_conf "$(printf 'APP_ROOT=%q' "$CASE_DIR/app-link")" 'SHARED_PATHS=logs'
	make_deploy
	run_deploy test --deploy
	assert_grep "$OUT" '^built '
}

t_archive_failures() {
	write_conf
	make_deploy
	mkdir -p "$CASE_DIR/fakebin"
	printf '#!/bin/sh\nexit 2\n' >"$CASE_DIR/fakebin/tar"
	chmod +x "$CASE_DIR/fakebin/tar"
	run env PATH="$CASE_DIR/fakebin:$PATH" "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 1
	assert_grep "$OUT" 'build of .* failed'
	assert_eq "$(release_dirs)$(staging_dirs)" ""
	rm "$CASE_DIR/fakebin/tar"
	printf '#!/bin/sh\nfor a in "$@"; do [ "$a" = archive ] && exit 3; done\nexec %s "$@"\n' "$(command -v git)" >"$CASE_DIR/fakebin/git"
	chmod +x "$CASE_DIR/fakebin/git"
	run env PATH="$CASE_DIR/fakebin:$PATH" "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 1
	assert_grep "$OUT" 'build of .* failed'
	assert_eq "$(release_dirs)$(staging_dirs)" ""
}

t_dotrelease_never_followed() {
	mkdir -p "$CASE_DIR/outside"
	echo keep >"$CASE_DIR/outside/target"
	ln -s "$CASE_DIR/outside/target" "$ORIGIN/.release"
	local tip id
	tip=$(origin_commit_all release-link)
	write_conf
	make_deploy
	run_deploy test --deploy
	id=$(the_release)
	assert_eq "$(head -n 1 "$APP_ROOT/releases/$id/.release")" "sha=$tip"
	assert_eq "$(<"$CASE_DIR/outside/target")" keep
	git -C "$ORIGIN" rm -q .release
	git -C "$ORIGIN" commit -q -m no-release-link
	write_conf 'build() { mkdir .release; }'
	run_deploy test --deploy
	id=$(<"$APP_ROOT/state/deployed")
	[[ -f "$APP_ROOT/releases/$id/.release" ]] || fail ".release is not a regular file"
}

t_release_ids_unique() {
	write_conf
	make_deploy
	run_deploy test --force
	run_deploy test --force
	assert_eq "$(release_dirs | wc -l)" 2
}

t_short_builds_repeated() {
	write_conf 'build() { true; }'
	make_deploy
	for _ in {1..10}; do
		run_deploy test --force
		assert_grep "$OUT" '^built '
		assert_no_grep "$OUT" 'left processes'
	done
}

# ---------- phase e helpers ----------

# Print state/<name>, or nothing if absent.
state() { cat "$APP_ROOT/state/$1" 2>/dev/null || true; }

# Print the release id that current points at.
live_id() { basename "$(readlink "$APP_ROOT/current")"; }

# Print the units restarted so far (systemctl stub log), space-separated, in order.
restarts() { grep '^systemctl restart ' "$STUB_LOG" | cut -d' ' -f3 | paste -sd' ' -; }

# Print the release id unit <u> runs, per the systemctl stub.
running() { basename "$(cat "$STUB_STATE/running.$1")"; }

# Run --deploy, fail unless it succeeded, print the deployed id.
deploy_ok() {
	run_deploy test --deploy
	[[ "$RC" == 0 ]] || fail "deploy failed (rc $RC): $(<"$OUT")"
	state deployed
}

# Drop all deploy state and stub records, keeping origin and the conf.
reset_app() {
	rm -rf "$APP_ROOT/state" "$APP_ROOT/releases" "$APP_ROOT/current" "$APP_ROOT/current.tmp" "$APP_ROOT/repo.git"
	rm -f "$STUB_STATE"/running.* "$STUB_STATE"/*.seq "$STUB_STATE/curl_force"
	: >"$STUB_LOG"
}

# Clear a hold by hand (stands in for --resume until phase g).
clear_hold() {
	rm -f "$APP_ROOT/state/HOLD"
	printf 'op=deploy phase=done old=- new=- unit=- hook=no ts=1\n' >"$APP_ROOT/state/journal"
}

# Assert a held journal record whose failed= matches <regex>, plus a HOLD file.
assert_held() {
	assert_grep "$APP_ROOT/state/journal" "^op=deploy phase=held .* failed=$1 reason="
	assert_file "$APP_ROOT/state/HOLD"
}

# Print the journal's phase field.
journal_phase() { sed -n 's/^op=[a-z]* phase=\([^ ]*\) .*/\1/p' "$APP_ROOT/state/journal"; }

# Print the current link target, or nothing.
link_target() { readlink "$APP_ROOT/current" 2>/dev/null || true; }

# Run --deploy with fault point <point> armed (DIE_AT) and require the kill.
die_at() {
	run env DIE_AT="$1" "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	[[ "$RC" == 137 ]] || fail "$1: expected a kill (137), got $RC: $(<"$OUT")"
}

# Assert the last run recovered by rolling back to <a> (all units, pins, link) and rejected <bad_sha>.
assert_rolled_back() {
	assert_rc 1
	assert_grep "$OUT" 'recovering interrupted '
	assert_grep "$OUT" 'rolled back'
	assert_eq "$(live_id)" "$1"
	assert_eq "$(running app@1.service) $(running app@2.service)" "$1 $1"
	assert_eq "$(state unit.app@1.service) $(state unit.app@2.service)" "$1 $1"
	assert_eq "$(state rejected)" "$2"
	assert_eq "$(state deployed)" "$1"
	assert_grep "$APP_ROOT/state/journal" '^op=deploy phase=done '
}

# Print everything recovery may change: identity and control files, link, releases, unit pins, refs, restarts.
snapshot() {
	local f
	for f in journal HOLD deployed last_good previous rejected; do printf '%s=%s\n' "$f" "$(state "$f")"; done
	link_target
	release_dirs
	for f in "$APP_ROOT"/state/unit.*; do
		if [[ -e "$f" ]]; then printf '%s=%s\n' "${f##*/}" "$(<"$f")"; fi
	done
	git -C "$APP_ROOT/repo.git" for-each-ref --format='%(refname)' refs/deployed/ 2>/dev/null || true
	restarts || true # grep finds nothing before the first restart
}

# Run --deploy again: exit 0, recover nothing, change nothing (the second reconcile is a no-op).
assert_noop_rerun() {
	local before
	before=$(snapshot)
	run_deploy test --deploy
	assert_rc 0
	assert_no_grep "$OUT" 'recovering'
	assert_eq "$(snapshot)" "$before" "rerun changed state"
}

# ---------- phase e: switch, restart, rollback, commit, prune ----------

t_first_deploy_ok() {
	write_conf
	make_deploy
	local tip id
	tip=$(origin_tip)
	id=$(deploy_ok)
	assert_eq "$(readlink "$APP_ROOT/current")" "$APP_ROOT/releases/$id"
	assert_eq "$(state last_good)" "$id"
	assert_no_file "$APP_ROOT/state/previous"
	assert_eq "$(state unit.app@1.service) $(state unit.app@2.service)" "$id $id"
	assert_eq "$(grep '^sudo ' "$STUB_LOG")" \
		"$(printf 'sudo -n systemctl restart app@1.service\nsudo -n systemctl restart app@2.service')"
	assert_eq "$(running app@1.service) $(running app@2.service)" "$id $id"
	assert_eq "$(git -C "$APP_ROOT/repo.git" rev-parse "refs/deployed/$id")" "$tip"
	assert_grep "$APP_ROOT/state/journal" ' phase=done '
	assert_grep "$STUB_STATE/journal.log" "\[INFO\] .* test: deployed $id"
	assert_grep "$STUB_LOG" '^curl -q -s -o /dev/null --noproxy \* -w %\{http_code\} -m [0-9]+ http://stub/app@1\.service$'
	run_deploy test --deploy
	assert_rc 0
	assert_grep "$OUT" 'up to date'
}

t_first_deploy_health_fail() {
	write_conf
	make_deploy
	echo 500 >"$STUB_STATE/curl_force"
	run_deploy test --deploy
	assert_rc 1
	assert_held 'restarting:app@1\.service'
	assert_grep "$APP_ROOT/state/journal" ' old=- .* hook=no .*reason=first deploy'
	assert_grep "$STUB_STATE/journal.log" '\[CRIT\]'
	assert_eq "$(restarts)" app@1.service
	assert_eq "$(live_id)" "$(the_release)"
	assert_no_file "$APP_ROOT/state/deployed"
	rm "$STUB_STATE/curl_force"
	run_deploy test --deploy
	assert_rc 0
	assert_grep "$OUT" 'held:'
	assert_eq "$(restarts)" app@1.service
}

t_second_deploy_ok() {
	write_conf
	make_deploy
	local a b
	a=$(deploy_ok)
	origin_commit app.js v2 >/dev/null
	printf '%040d\n' 0 >"$APP_ROOT/state/rejected"
	b=$(deploy_ok)
	[[ "$a" != "$b" ]] || fail "second deploy reused the id"
	assert_eq "$(state previous)" "$a"
	assert_eq "$(state last_good)" "$b"
	assert_no_file "$APP_ROOT/state/rejected"
	assert_eq "$(restarts)" "app@1.service app@2.service app@1.service app@2.service"
}

t_watch_paths_full() {
	write_conf WATCH_PATHS=src
	make_deploy
	origin_commit src/a.js 1 >/dev/null
	local a b
	a=$(deploy_ok)
	origin_commit docs/x.md 1 >/dev/null
	run_deploy test --deploy
	assert_rc 0
	assert_grep "$OUT" 'no changes under WATCH_PATHS'
	assert_eq "$(state deployed)" "$a"
	assert_eq "$(restarts)" "app@1.service app@2.service"
	origin_commit src/b.js 1 >/dev/null
	b=$(deploy_ok)
	[[ "$b" != "$a" ]] || fail "related change was not deployed"
}

t_health_fail_rollback() {
	write_conf
	make_deploy
	local a bad
	a=$(deploy_ok)
	bad=$(origin_commit health.app@2.service 500)
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'rolled back'
	assert_eq "$(restarts)" "app@1.service app@2.service app@1.service app@2.service app@1.service app@2.service"
	assert_eq "$(live_id)" "$a"
	assert_eq "$(running app@1.service) $(running app@2.service)" "$a $a"
	assert_eq "$(state unit.app@1.service) $(state unit.app@2.service)" "$a $a"
	assert_eq "$(state rejected)" "$bad"
	assert_eq "$(state deployed)" "$a"
	assert_grep "$APP_ROOT/state/journal" ' phase=done '
	assert_grep "$STUB_STATE/journal.log" '\[WARN\] .*rolled back'
	assert_eq "$(release_dirs | wc -l)" 2
	run_deploy test --deploy
	assert_rc 0
	assert_grep "$OUT" 'was rejected'
	assert_eq "$(restarts | wc -w)" 6
	git -C "$ORIGIN" rm -q health.app@2.service
	origin_commit_all fixed >/dev/null
	[[ "$(deploy_ok)" != "$a" ]] || fail "fixed commit not deployed"
}

t_restart_fail_rollback() {
	write_conf
	make_deploy
	local a bad
	a=$(deploy_ok)
	bad=$(origin_commit fail-restart.app@1.service 1)
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'rolled back'
	assert_eq "$(live_id)" "$a"
	assert_eq "$(state rejected)" "$bad"
	git -C "$ORIGIN" rm -q fail-restart.app@1.service
	bad=$(origin_commit_all effect-but-failed)
	printf 'F\n' >"$STUB_STATE/systemctl.seq"
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'rolled back'
	assert_eq "$(running app@1.service)" "$a"
	assert_eq "$(state rejected)" "$bad"
	release_dirs | grep -q "^${bad:0:12}-" || fail "failed release was pruned"
}

t_rollback_fail_holds() {
	write_conf
	make_deploy
	local a
	a=$(deploy_ok)
	touch "$APP_ROOT/releases/$a/fail-restart.app@1.service"
	origin_commit health.app@1.service 500 >/dev/null
	run_deploy test --deploy
	assert_rc 1
	assert_held 'rolling-back:app@1\.service'
	assert_no_file "$APP_ROOT/state/rejected"
	assert_eq "$(live_id)" "$a"
	assert_grep "$STUB_STATE/journal.log" '\[CRIT\]'
	run_deploy test --tick
	assert_rc 0
	assert_grep "$OUT" 'held:'
}

t_force_live_sha_full() {
	write_conf
	make_deploy
	tree_sum() { (cd "$APP_ROOT/releases/$1" && find . -type f -exec sha256sum {} + | sort | sha256sum); }
	local a b before
	a=$(deploy_ok)
	before=$(tree_sum "$a")
	run_deploy test --force
	assert_rc 0
	b=$(state deployed)
	[[ "$b" != "$a" && "${b:0:12}" == "${a:0:12}" ]] || fail "--force did not build a new id of the same sha"
	assert_eq "$(state previous)" "$a"
	assert_eq "$(tree_sum "$a")" "$before"
}

t_force_push_refs() {
	write_conf
	make_deploy
	local old a new
	old=$(origin_commit app.js v1)
	a=$(deploy_ok)
	new=$(origin_rewrite app.js v1-rewritten)
	[[ "$(deploy_ok)" == "${new:0:12}"-* ]] || fail "rewritten tip not deployed"
	assert_eq "$(git -C "$APP_ROOT/repo.git" rev-parse "refs/deployed/$a")" "$old"
	git -C "$APP_ROOT/repo.git" cat-file -e "$old^{commit}" || fail "old commit unreachable"
}

t_prune() {
	write_conf KEEP_RELEASES=2
	make_deploy
	local ids=() i repo="$APP_ROOT/repo.git"
	ids+=("$(deploy_ok)")
	for i in 1 2 3 4; do
		sleep 1
		origin_commit app.js "v$i" >/dev/null
		ids+=("$(deploy_ok)")
	done
	# KEEP_RELEASES=2 newest; they are also deployed/last_good and previous
	assert_eq "$(release_dirs)" "$(printf '%s\n' "${ids[3]}" "${ids[4]}" | sort)"
	for i in 0 1 2; do
		if git -C "$repo" rev-parse --verify --quiet "refs/deployed/${ids[$i]}" >/dev/null; then
			fail "ref of pruned ${ids[$i]} kept"
		fi
	done
	# a stale unit file protects its ids even when the dir is gone; an unprotected orphan ref is removed
	echo "${ids[3]}" >"$APP_ROOT/state/unit.old-app.service"
	rm -rf "${APP_ROOT:?}/releases/${ids[3]}"
	git -C "$repo" update-ref refs/deployed/bbbbbbbbbbbb-20200101T000000-abcd "$(origin_tip)"
	sleep 1
	origin_commit app.js v5 >/dev/null
	deploy_ok >/dev/null
	git -C "$repo" rev-parse --verify --quiet "refs/deployed/${ids[3]}" >/dev/null || fail "protected ref removed"
	if git -C "$repo" rev-parse --verify --quiet refs/deployed/bbbbbbbbbbbb-20200101T000000-abcd >/dev/null; then
		fail "unprotected orphan ref kept"
	fi
	local before
	before=$(release_dirs)
	echo garbage >"$APP_ROOT/state/unit.bad.service"
	origin_commit app.js v6 >/dev/null
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'corrupt state'
	for i in $before; do assert_file "$APP_ROOT/releases/$i"; done
}

t_post_switch_ok() {
	write_conf 'post_switch() { cp "$STATE_DIR/journal" "$APP_ROOT/../hook.journal"; pwd > "$APP_ROOT/../hook.pwd"; echo "$RELEASE_DIR" > "$APP_ROOT/../hook.rel"; }'
	make_deploy
	local id
	id=$(deploy_ok)
	assert_grep "$CASE_DIR/hook.journal" "^op=deploy phase=importing old=- new=$id unit=- hook=no ts="
	assert_eq "$(<"$CASE_DIR/hook.pwd")" "$APP_ROOT/releases/$id"
	assert_eq "$(<"$CASE_DIR/hook.rel")" "$APP_ROOT/releases/$id"
	assert_grep "$APP_ROOT/state/journal" ' phase=done '
}

t_post_switch_fail_holds() {
	write_conf
	make_deploy
	local a
	a=$(deploy_ok)
	write_conf 'post_switch() { exit 4; }'
	origin_commit app.js v2 >/dev/null
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	assert_grep "$APP_ROOT/state/journal" ' hook=no '
	[[ "$(live_id)" != "$a" ]] || fail "link should stay on the new release"
	assert_eq "$(restarts | wc -w)" 2
	assert_eq "$(state deployed)" "$a"
	assert_grep "$STUB_STATE/journal.log" '\[CRIT\]'
}

t_health_fail_after_hook_holds() {
	write_conf
	make_deploy
	local a
	a=$(deploy_ok)
	write_conf 'post_switch() { true; }'
	origin_commit health.app@1.service 500 >/dev/null
	run_deploy test --deploy
	assert_rc 1
	assert_held 'restarting:app@1\.service'
	assert_grep "$APP_ROOT/state/journal" ' hook=yes '
	[[ "$(live_id)" != "$a" ]] || fail "link should stay on the new release"
	assert_eq "$(restarts | wc -w)" 3
	assert_eq "$(state deployed)" "$a"
	assert_no_file "$APP_ROOT/state/rejected"
}

t_current_not_symlink() {
	write_conf
	make_deploy
	mkdir -p "$APP_ROOT/current"
	echo keep >"$APP_ROOT/current/x"
	run_deploy test --deploy
	assert_rc 1
	assert_grep "$OUT" 'not a symlink'
	assert_eq "$(restarts)" ""
	assert_eq "$(<"$APP_ROOT/current/x")" keep
	assert_eq "$(release_dirs)" ""
}

t_health_checks() {
	write_conf 'SERVICES="app@1.service|http://stub/app@1.service|any"'
	make_deploy
	new_commit() { origin_commit app.js "$1" >/dev/null; }
	expect_rollback() {
		run_deploy test --deploy
		if [[ "$RC" != 1 ]] || ! grep -q 'rolled back' "$OUT"; then fail "$1: expected a rollback: $(<"$OUT")"; fi
	}
	deploy_ok >/dev/null
	new_commit a
	echo 503 >"$STUB_STATE/curl.seq"
	deploy_ok >/dev/null
	new_commit b
	printf '000\n000\n' >"$STUB_STATE/curl.seq"
	expect_rollback "any + connection refused"
	new_commit c
	printf 'T\nT\n' >"$STUB_STATE/curl.seq"
	expect_rollback "any + timeout"
	new_commit d
	printf 'abc\nabc\n' >"$STUB_STATE/curl.seq"
	expect_rollback "malformed code"
	write_conf 'SERVICES="app@1.service|http://stub/app@1.service|2xx"'
	new_commit e
	printf '301\n301\n' >"$STUB_STATE/curl.seq"
	expect_rollback "2xx + redirect"
	write_conf 'SERVICES="app@1.service|http://stub/app@1.service|2xx"' HEALTH_TIMEOUT=5
	new_commit f
	printf '500\n500\n200\n' >"$STUB_STATE/curl.seq"
	local before
	before=$(grep -c '^curl ' "$STUB_LOG")
	deploy_ok >/dev/null
	assert_eq "$(($(grep -c '^curl ' "$STUB_LOG") - before))" 3
	new_commit g
	: >"$STUB_LOG"
	run env http_proxy=http://proxy.invalid HTTPS_PROXY=http://proxy.invalid "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 0
	assert_grep "$STUB_LOG" '^curl -q .*--noproxy \*'
}

t_held_reconcile() {
	write_conf
	make_deploy
	echo 500 >"$STUB_STATE/curl_force"
	run_deploy test --deploy
	assert_rc 1
	local reason
	reason=$(sed -n 's/.* reason=//p' "$APP_ROOT/state/journal")
	[[ -n "$reason" ]] || fail "held record has no reason"
	rm "$APP_ROOT/state/HOLD" "$STUB_STATE/curl_force"
	for _ in 1 2; do
		run_deploy test --deploy
		assert_rc 0
		assert_grep "$OUT" 'held:'
		assert_eq "$(state HOLD)" "$reason"
		assert_eq "$(restarts)" app@1.service
	done
}

t_held_fault_points() {
	write_conf
	make_deploy
	local point reason
	for point in 'write:journal#4' tmp:HOLD write:HOLD; do
		reset_app
		echo 500 >"$STUB_STATE/curl_force"
		run env DIE_AT="$point" "$BASH" "$CASE_DIR/deploy.sh" test --deploy
		[[ "$RC" == 137 ]] || fail "$point: expected a kill, got $RC: $(<"$OUT")"
		rm "$STUB_STATE/curl_force"
		reason=$(sed -n 's/.* reason=//p' "$APP_ROOT/state/journal")
		for _ in 1 2; do
			run_deploy test --deploy
			assert_rc 0
			assert_grep "$OUT" 'held:'
			assert_eq "$(state HOLD)" "$reason"
		done
	done
	reset_app
	echo 500 >"$STUB_STATE/curl_force"
	run env DIE_AT='tmp:journal#4' "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 137
	assert_grep "$APP_ROOT/state/journal" ' phase=restarting:app@1\.service '
	run_deploy test --deploy
	assert_rc 1
	assert_held 'restarting:app@1\.service'
	assert_grep "$APP_ROOT/state/journal" 'reason=first deploy'
}

t_unit_names() {
	local long80 long81 id reason
	long80="$(printf 'a%.0s' {1..72}).service"
	long81="b$long80"
	make_deploy
	assert_conf_refused SERVICES "SERVICES=\"$long81|http://stub/$long81\""
	assert_conf_refused SERVICES 'SERVICES="-x.service|http://stub/x"'
	write_conf "SERVICES=\"$long80|http://stub/$long80\""
	id=$(deploy_ok)
	assert_eq "$(state "unit.$long80")" "$id"
	reason=$(printf 'r%.0s' {1..200})
	printf 'op=deploy phase=held old=%s new=%s unit=%s hook=yes ts=1 failed=rolling-back:%s reason=%s\n' \
		"$id" "$id" "$long80" "$long80" "$reason" >"$APP_ROOT/state/journal"
	rm -f "$APP_ROOT/state/HOLD"
	run_deploy test --deploy
	assert_rc 0
	assert_grep "$OUT" 'held:'
	assert_eq "$(state HOLD)" "$reason"
}

t_unit_pinning() {
	write_conf KEEP_RELEASES=1
	make_deploy
	local a b c
	a=$(deploy_ok)
	write_conf KEEP_RELEASES=1 'post_switch() { exit 4; }'
	origin_commit app.js v2 >/dev/null
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	b=$(journal_new)
	assert_eq "$(state unit.app@2.service)" "$b $a"
	systemctl restart app@2.service
	assert_eq "$(running app@2.service)" "$b"
	write_conf KEEP_RELEASES=1 'SERVICES="app@1.service|http://stub/app@1.service"'
	clear_hold
	sleep 1
	origin_commit app.js v3 >/dev/null
	c=$(deploy_ok)
	sleep 1
	origin_commit app.js v4 >/dev/null
	deploy_ok >/dev/null
	assert_file "$APP_ROOT/releases/$a"
	assert_file "$APP_ROOT/releases/$b"
	systemctl stop app@2.service
	systemctl disable app@2.service
	rm "$APP_ROOT/state/unit.app@2.service"
	sleep 1
	origin_commit app.js v5 >/dev/null
	deploy_ok >/dev/null
	assert_no_file "$APP_ROOT/releases/$a"
	assert_no_file "$APP_ROOT/releases/$b"
	assert_no_file "$APP_ROOT/releases/$c"
}

t_unit_union_overflow() {
	write_conf
	make_deploy
	local a i ids=()
	a=$(deploy_ok)
	for i in 1 2 3 4 5 6 7 8; do ids+=("$(printf '%012x' "$i")-20200101T00000$i-abcd"); done
	printf '%s\n' "${ids[*]}" >"$APP_ROOT/state/unit.ghost.service"
	origin_commit app.js v2 >/dev/null
	run_deploy test --deploy
	assert_rc 1
	assert_held switching
	assert_grep "$APP_ROOT/state/journal" 'reason=.*too many unresolved'
	assert_eq "$(live_id)" "$a"
	assert_eq "$(restarts | wc -w)" 2
}

t_unit_two_uncertain() {
	write_conf 'SERVICES="app@1.service|http://stub/app@1.service"'
	make_deploy
	local a b c id pins
	a=$(deploy_ok)
	origin_commit app.js v2 >/dev/null
	printf '1\n1\n' >"$STUB_STATE/systemctl.seq"
	run_deploy test --deploy
	assert_rc 1
	assert_held 'rolling-back:app@1\.service'
	b=$(journal_new)
	clear_hold
	origin_commit app.js v3 >/dev/null
	printf '1\n1\n' >"$STUB_STATE/systemctl.seq"
	run_deploy test --deploy
	assert_rc 1
	c=$(journal_new)
	pins=" $(state unit.app@1.service) "
	for id in "$a" "$b" "$c"; do [[ "$pins" == *" $id "* ]] || fail "$id not pinned: [$pins]"; done
	write_conf KEEP_RELEASES=1 'SERVICES="app@2.service|http://stub/app@2.service"'
	clear_hold
	sleep 1
	origin_commit app.js v4 >/dev/null
	deploy_ok >/dev/null
	sleep 1
	origin_commit app.js v5 >/dev/null
	deploy_ok >/dev/null
	for id in "$a" "$b" "$c"; do assert_file "$APP_ROOT/releases/$id"; done
	systemctl stop app@1.service
	systemctl disable app@1.service
	rm "$APP_ROOT/state/unit.app@1.service"
	sleep 1
	origin_commit app.js v6 >/dev/null
	deploy_ok >/dev/null
	for id in "$a" "$b" "$c"; do assert_no_file "$APP_ROOT/releases/$id"; done
}

t_unit_collapse_points() {
	write_conf 'SERVICES="app@1.service|http://stub/app@1.service"'
	make_deploy
	local point a b
	for point in 'tmp:unit.app@1.service#3' 'write:unit.app@1.service#3'; do
		reset_app
		a=$(deploy_ok)
		origin_commit app.js "$point" >/dev/null
		run env DIE_AT="$point" "$BASH" "$CASE_DIR/deploy.sh" test --deploy
		assert_rc 137
		b=$(journal_new)
		assert_grep "$APP_ROOT/state/journal" ' phase=restarting:app@1\.service '
		case "$point" in
		tmp:*) assert_eq "$(state unit.app@1.service)" "$b $a" ;;
		*) assert_eq "$(state unit.app@1.service)" "$b" ;;
		esac
	done
}

# ---------- phase f: reconcile interrupted deploys ----------

# Wait up to 10s for a line of <file> to match <regex>.
wait_for() {
	for _ in {1..100}; do
		grep -qE -- "$2" "$1" 2>/dev/null && return 0
		sleep 0.1
	done
	fail "timed out waiting for /$2/ in $1"
}

t_recover_deploy_points() {
	make_deploy
	local spec point regex expect hookconf a b bad phase live before
	for spec in \
		'write:journal#2|phase=switching .* hook=no |rollback|' \
		'switch:linked|phase=switching |rollback|' \
		'switch:swapped|phase=switching |rollback|' \
		'switch:synced|phase=switching |rollback|' \
		'restart:app@1.service|phase=restarting:app@1\.service .*unit=app@1\.service hook=no |rollback|' \
		'restarted:app@1.service|phase=restarting:app@1\.service |rollback|' \
		'write:unit.app@1.service#3|phase=restarting:app@1\.service |rollback|' \
		'write:journal#3|phase=importing .* hook=no |held|hook' \
		'write:journal#4|phase=imported .* hook=yes |held|hook' \
		'restart:app@2.service|phase=restarting:app@2\.service .* hook=yes |held|hook' \
		'write:journal#5|phase=committing |commit|' \
		'commit:ref|phase=committing |commit|' \
		'write:deployed|phase=committing |commit|' \
		'write:last_good|phase=committing |commit|' \
		'write:previous|phase=committing |commit|' \
		'clear:rejected|phase=committing |commit|'; do
		IFS='|' read -r point regex expect hookconf <<<"$spec"
		reset_app
		if [[ -n "$hookconf" ]]; then write_conf 'post_switch() { true; }'; else write_conf; fi
		a=$(deploy_ok)
		bad=$(origin_commit app.js "$point")
		die_at "$point"
		grep -qE -- "$regex" "$APP_ROOT/state/journal" || fail "$point: journal [$(state journal)] !~ $regex"
		case "$point" in
		write:journal#2 | switch:linked) assert_eq "$(live_id)" "$a" ;;
		switch:*) [[ "$(live_id)" != "$a" ]] || fail "$point: link not swapped" ;;
		restart:app@1.service) assert_eq "$(restarts | wc -w)" 2 ;;
		restarted:app@1.service) assert_eq "$(restarts | wc -w)" 3 ;;
		esac
		b=$(journal_new) phase=$(journal_phase) live=$(link_target) before=$(restarts)
		run_deploy test --deploy
		assert_grep "$OUT" "recovering interrupted $phase of $b"
		case "$expect" in
		rollback) assert_rolled_back "$a" "$bad" ;;
		held)
			assert_rc 1
			assert_held "$phase"
			assert_eq "$(link_target)" "$live"
			assert_eq "$(state deployed)" "$a"
			assert_no_file "$APP_ROOT/state/rejected"
			assert_eq "$(restarts)" "$before"
			;;
		commit)
			assert_rc 0
			assert_eq "$(state deployed) $(state last_good) $(state previous) $(live_id)" "$b $b $a $b"
			assert_eq "$(git -C "$APP_ROOT/repo.git" rev-parse "refs/deployed/$b")" "$bad"
			assert_grep "$APP_ROOT/state/journal" '^op=deploy phase=done '
			assert_grep "$OUT" 'up to date'
			;;
		esac
		assert_noop_rerun
	done
	for point in prune:dir prune:ref; do
		reset_app
		write_conf KEEP_RELEASES=1
		deploy_ok >/dev/null
		sleep 1
		origin_commit app.js "p1 $point" >/dev/null
		a=$(deploy_ok)
		sleep 1
		origin_commit app.js "p2 $point" >/dev/null
		die_at "$point"
		assert_grep "$APP_ROOT/state/journal" ' phase=committing '
		b=$(journal_new)
		run_deploy test --deploy
		assert_rc 0
		assert_grep "$OUT" "recovering interrupted committing of $b"
		assert_eq "$(state deployed) $(state previous)" "$b $a"
		assert_eq "$(release_dirs | paste -sd' ' -)" "$(printf '%s\n' "$a" "$b" | sort | paste -sd' ' -)"
		assert_eq "$(git -C "$APP_ROOT/repo.git" for-each-ref --format='%(refname:strip=2)' refs/deployed/ | sort | paste -sd' ' -)" \
			"$(printf '%s\n' "$a" "$b" | sort | paste -sd' ' -)"
		assert_noop_rerun
	done
}

t_recover_first_deploy() {
	write_conf
	make_deploy
	local point phase live
	for point in 'write:journal#2' switch:swapped restart:app@1.service restarted:app@2.service; do
		reset_app
		die_at "$point"
		phase=$(journal_phase) live=$(link_target)
		run_deploy test --deploy
		assert_rc 1
		assert_held "$phase"
		assert_grep "$APP_ROOT/state/journal" ' old=- .*reason=first deploy'
		assert_no_file "$APP_ROOT/state/deployed"
		assert_eq "$(link_target)" "$live"
		assert_noop_rerun
	done
}

t_recover_rollback_points() {
	write_conf
	make_deploy
	local point a bad
	for point in 'write:journal#5' 'switch:swapped#2' 'restarted:app@1.service#2' tmp:rejected write:rejected 'tmp:journal#6'; do
		reset_app
		origin_commit health.app@2.service 200 >/dev/null
		a=$(deploy_ok)
		bad=$(origin_commit health.app@2.service 500)
		die_at "$point"
		assert_grep "$APP_ROOT/state/journal" ' phase=rolling-back '
		run_deploy test --deploy
		assert_grep "$OUT" 'recovering interrupted rolling-back'
		assert_rolled_back "$a" "$bad"
		assert_noop_rerun
	done
}

t_recover_double_crash() {
	write_conf
	make_deploy
	local a b bad
	a=$(deploy_ok)
	bad=$(origin_commit app.js v2)
	die_at restart:app@1.service
	die_at switch:swapped
	assert_grep "$APP_ROOT/state/journal" ' phase=rolling-back '
	run_deploy test --deploy
	assert_rolled_back "$a" "$bad"
	assert_noop_rerun

	reset_app
	write_conf KEEP_RELEASES=1
	deploy_ok >/dev/null
	sleep 1
	origin_commit app.js v3 >/dev/null
	a=$(deploy_ok)
	sleep 1
	origin_commit app.js v4 >/dev/null
	die_at write:deployed
	b=$(journal_new)
	die_at write:last_good
	die_at prune:dir
	assert_grep "$APP_ROOT/state/journal" ' phase=committing '
	run_deploy test --deploy
	assert_rc 0
	assert_eq "$(state deployed) $(state last_good) $(state previous)" "$b $b $a"
	assert_eq "$(release_dirs | wc -l)" 2
	assert_noop_rerun

	reset_app
	write_conf 'post_switch() { true; }'
	deploy_ok >/dev/null
	origin_commit app.js v5 >/dev/null
	die_at 'write:journal#3'
	die_at 'write:journal#1'
	assert_grep "$APP_ROOT/state/journal" '^op=deploy phase=held .* failed=importing reason='
	assert_no_file "$APP_ROOT/state/HOLD"
	run_deploy test --deploy
	assert_rc 0
	assert_grep "$OUT" 'held:'
	assert_file "$APP_ROOT/state/HOLD"
	assert_noop_rerun
}

t_recover_group_kill() {
	write_conf HEALTH_TIMEOUT=30
	make_deploy
	local a bad pid hookpg
	a=$(deploy_ok)
	bad=$(origin_commit health.app@1.service 500)
	# setsid from a non-leader doesn't fork, so $! is the new process group: like the unit's cgroup kill.
	setsid "$BASH" "$CASE_DIR/deploy.sh" test --deploy >"$CASE_DIR/killed.out" 2>&1 &
	pid=$!
	wait_for "$APP_ROOT/state/journal" ' phase=restarting:app@1\.service '
	kill -KILL -- "-$pid"
	wait "$pid" 2>/dev/null || true
	run_deploy test --deploy
	assert_rolled_back "$a" "$bad"
	assert_noop_rerun

	write_conf "$(printf 'post_switch() { ps -o pgid= -p $$ > %q; sleep 30; }' "$CASE_DIR/hookpg")"
	origin_commit app.js v3 >/dev/null
	setsid "$BASH" "$CASE_DIR/deploy.sh" test --deploy >"$CASE_DIR/killed.out" 2>&1 &
	pid=$!
	wait_for "$CASE_DIR/hookpg" '[0-9]'
	assert_grep "$APP_ROOT/state/journal" ' phase=importing '
	hookpg=$(tr -d ' ' <"$CASE_DIR/hookpg")
	kill -KILL -- "-$pid" "-$hookpg"
	wait "$pid" 2>/dev/null || true
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	if pgrep -g "$hookpg" >/dev/null; then fail "hook processes survived the group kill"; fi
	assert_noop_rerun
}

t_recover_before_gates() {
	write_conf
	make_deploy
	local a bad
	a=$(deploy_ok)
	bad=$(origin_commit app.js v2)
	die_at restart:app@1.service
	write_conf ENABLED=no
	run_deploy test --tick
	assert_rolled_back "$a" "$bad"
	write_conf POLL_INTERVAL=3600
	bad=$(origin_commit app.js v3)
	die_at restart:app@1.service
	date +%s >"$APP_ROOT/state/last_poll"
	run_deploy test --tick
	assert_rolled_back "$a" "$bad"
}

t_commit_write_failures() {
	write_conf
	make_deploy
	local a b c point bad
	a=$(deploy_ok)
	origin_commit app.js v2 >/dev/null
	run env FAIL_AT='write:unit.app@1.service#1' "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 1
	assert_grep "$APP_ROOT/state/journal" ' phase=building '
	assert_eq "$(live_id)" "$a"
	assert_eq "$(state deployed)" "$a"
	b=$(deploy_ok)
	[[ "$b" != "$a" ]] || fail "retry did not deploy"
	origin_commit app.js v3 >/dev/null
	run env FAIL_AT=tmp:deployed "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 1
	assert_grep "$APP_ROOT/state/journal" ' phase=committing '
	assert_eq "$(state deployed)" "$b"
	c=$(journal_new)
	run_deploy test --deploy
	assert_rc 0
	assert_grep "$OUT" "recovering interrupted committing of $c"
	assert_eq "$(state deployed) $(state previous)" "$c $b"
	assert_noop_rerun
	for point in 'tmp:journal#1' 'write:journal#1'; do
		bad=$(origin_commit app.js "$point")
		die_at restart:app@1.service
		run env FAIL_AT="$point" "$BASH" "$CASE_DIR/deploy.sh" test --deploy
		assert_rc 1
		case "$point" in
		tmp:*) assert_grep "$APP_ROOT/state/journal" ' phase=restarting:app@1\.service ' ;;
		*) assert_grep "$APP_ROOT/state/journal" ' phase=rolling-back ' ;;
		esac
		run_deploy test --deploy
		assert_rolled_back "$c" "$bad"
		assert_noop_rerun
	done
	write_conf 'post_switch() { true; }'
	origin_commit app.js hooked >/dev/null
	die_at 'write:journal#3'
	run env FAIL_AT='tmp:journal#1' "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 1
	assert_grep "$APP_ROOT/state/journal" ' phase=importing '
	assert_no_file "$APP_ROOT/state/HOLD"
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	assert_noop_rerun
}

t_recover_corrupt_record() {
	write_conf
	make_deploy
	local a b ghost=ffffffffffff-20200101T000000-abcd rec before
	a=$(deploy_ok)
	origin_commit app.js v2 >/dev/null
	b=$(deploy_ok)
	for rec in \
		"phase=switching old=$b new=$ghost unit=- hook=no|corrupt state" \
		"phase=restarting:app@1.service old=$a new=$b unit=app@1.service hook=no|corrupt state" \
		"phase=switching old=$b new=$b unit=- hook=no|corrupt state" \
		"phase=committing old=$b new=$a unit=- hook=no|corrupt state" \
		"phase=committing old=$ghost new=$b unit=- hook=no|corrupt state" \
		"phase=bogus old=$b new=$a unit=- hook=no|corrupt state"; do
		printf 'op=deploy %s ts=1\n' "${rec%|*}" >"$APP_ROOT/state/journal"
		before=$(snapshot)
		run_deploy test --deploy
		assert_rc 1
		assert_grep "$OUT" "${rec#*|}"
		assert_eq "$(snapshot)" "$before" "${rec%|*}"
	done
	for rec in \
		"phase=rolling-back old=$ghost new=$b unit=- hook=no ts=1" \
		"phase=rolling-back old=- new=$b unit=- hook=no ts=1" \
		"phase=rolling-back old=$a new=$b unit=app@1.service hook=no ts=1" \
		"phase=rolling-back old=$a new=$b unit=- hook=no ts=1 failed=rolling-back reason=x" \
		"phase=rolling-back old=$a new=$b unit=- hook=yes ts=1" \
		"phase=switching old=$a new=$b unit=- hook=no ts=1"; do
		printf 'op=rollback %s\n' "$rec" >"$APP_ROOT/state/journal"
		before=$(snapshot)
		run_deploy test --deploy
		assert_rc 1
		assert_grep "$OUT" 'corrupt state'
		assert_eq "$(snapshot)" "$before" "op=rollback $rec"
	done
}

t_recover_pins_and_fails() {
	write_conf
	make_deploy
	local a b i ids=() before
	a=$(deploy_ok)
	origin_commit app.js v2 >/dev/null
	die_at restart:app@1.service
	b=$(journal_new)
	echo "$b" >"$APP_ROOT/state/unit.ghost.service"
	die_at switch:linked
	assert_eq "$(state unit.ghost.service)" "$a $b"
	assert_eq "$(live_id)" "$b"
	run_deploy test --deploy
	assert_rolled_back "$a" "$(origin_tip)"
	assert_eq "$(state unit.ghost.service)" "$a $b"

	reset_app
	a=$(deploy_ok)
	origin_commit app.js v3 >/dev/null
	die_at restart:app@1.service
	b=$(journal_new)
	for i in 1 2 3 4 5 6 7 8; do ids+=("$(printf '%012x' "$i")-20200101T00000$i-abcd"); done
	printf '%s\n' "${ids[*]}" >"$APP_ROOT/state/unit.ghost.service"
	before=$(restarts)
	run_deploy test --deploy
	assert_rc 1
	assert_held rolling-back
	assert_grep "$APP_ROOT/state/journal" 'reason=.*too many unresolved'
	assert_eq "$(live_id)" "$b"
	assert_no_file "$APP_ROOT/state/rejected"
	assert_eq "$(restarts)" "$before"

	reset_app
	a=$(deploy_ok)
	origin_commit app.js v4 >/dev/null
	die_at restart:app@1.service
	touch "$APP_ROOT/releases/$a/fail-restart.app@1.service"
	run_deploy test --deploy
	assert_rc 1
	assert_held 'rolling-back:app@1\.service'
	assert_no_file "$APP_ROOT/state/rejected"
	assert_eq "$(state deployed)" "$a"
	assert_noop_rerun
}

# ---------- phase g: operator modes and webhook alerts ----------

# Print the sha recorded in releases/<id>/.release.
release_sha_of() { sed -n 's/^sha=//p' "$APP_ROOT/releases/$1/.release"; }

# Write a webhook file holding the fixture URL and print the conf line that points at it.
webhook_conf() {
	printf '%s\n' "${1:-https://hooks.example.invalid/T0/fake-token}" >"$CASE_DIR/webhook"
	printf 'ALERT_WEBHOOK_FILE=%q' "$CASE_DIR/webhook"
}

# Print how many posted webhook bodies match <regex>.
posted() { grep -cE -- "$1" "$STUB_STATE/alerts" 2>/dev/null || true; }

# Assert --resume refuses with <regex> and changes nothing.
assert_resume_refused() {
	local before
	before=$(snapshot)
	run_deploy test --resume
	assert_rc 1
	assert_grep "$OUT" "resume refused: $1"
	assert_eq "$(snapshot)" "$before" "refused resume changed state"
}

t_manual_hold_resume() {
	write_conf
	make_deploy
	local a b journal
	run_deploy test --hold
	assert_rc 0
	assert_eq "$(state HOLD)" "held by operator"
	run_deploy test --resume
	assert_rc 0
	assert_no_file "$APP_ROOT/state/HOLD"
	a=$(deploy_ok)
	journal=$(state journal)
	run_deploy test --hold 'freeze; see ticket 42'
	assert_rc 0
	assert_eq "$(state HOLD)" "freeze_ see ticket 42"
	assert_eq "$(state journal)" "$journal"
	assert_grep "$STUB_STATE/journal.log" '\[INFO\] .*held by operator: freeze_ see ticket 42'
	origin_commit app.js v2 >/dev/null
	rm -f "$APP_ROOT/state/last_poll"
	run_deploy test --tick
	assert_rc 0
	assert_grep "$OUT" 'held: freeze_ see ticket 42'
	assert_no_grep "$OUT" '^decide:'
	run_deploy test --hold again
	assert_eq "$(state HOLD)" again
	run env FAIL_AT=tmp:alerted_hold_at "$BASH" "$CASE_DIR/deploy.sh" test --hold still
	assert_rc 0
	assert_eq "$(state HOLD)" still
	die_mode() { run env DIE_AT="$1" "$BASH" "$CASE_DIR/deploy.sh" test --resume; assert_rc 137; }
	die_mode write:journal
	assert_grep "$APP_ROOT/state/journal" '^op=deploy phase=done '
	assert_file "$APP_ROOT/state/HOLD"
	run_deploy test --tick
	assert_rc 0
	assert_grep "$OUT" 'held:'
	die_mode clear:HOLD
	assert_no_file "$APP_ROOT/state/HOLD"
	run_deploy test --resume
	assert_rc 0
	assert_grep "$OUT" 'not held'
	b=$(deploy_ok)
	[[ "$b" != "$a" ]] || fail "resume did not let the next commit deploy"
	reset_app
	echo 500 >"$STUB_STATE/curl_force"
	run_deploy test --deploy
	assert_rc 1
	journal=$(state journal)
	run_deploy test --hold manual
	assert_rc 0
	assert_eq "$(state journal)" "$journal"
	assert_eq "$(state HOLD)" manual
}

t_manual_rollback() {
	write_conf KEEP_RELEASES=5
	make_deploy
	local a b bsha c c2 rejected
	a=$(deploy_ok)
	bsha=$(origin_commit app.js v2)
	b=$(deploy_ok)
	run_deploy test --rollback bogus
	assert_rc 64
	run_deploy test --rollback ffffffffffff-20200101T000000-abcd
	assert_rc 1
	assert_grep "$OUT" 'missing or invalid'
	assert_no_file "$APP_ROOT/state/HOLD"
	run_deploy test --rollback
	assert_rc 0
	assert_eq "$(state HOLD)" "manual rollback to $a"
	assert_eq "$(state deployed) $(live_id)" "$a $a"
	assert_eq "$(running app@1.service) $(running app@2.service)" "$a $a"
	assert_eq "$(state unit.app@1.service) $(state unit.app@2.service)" "$a $a"
	assert_eq "$(state rejected)" "$bsha"
	assert_grep "$APP_ROOT/state/journal" "^op=rollback phase=done old=$a new=$b unit=- hook=no "
	assert_eq "$(git -C "$APP_ROOT/repo.git" rev-parse "refs/deployed/$a")" "$(release_sha_of "$a")"
	assert_grep "$STUB_STATE/journal.log" "\[WARN\] .*manual rollback to $a"
	run_deploy test --tick
	assert_rc 0
	assert_grep "$OUT" 'held: manual rollback'
	run_deploy test --resume
	assert_rc 0
	rm -f "$APP_ROOT/state/last_poll"
	run_deploy test --tick
	assert_rc 0
	assert_grep "$OUT" 'was rejected'
	origin_commit app.js v3 >/dev/null
	c=$(deploy_ok)
	run_deploy test --rollback "$b"
	assert_rc 0
	assert_eq "$(state deployed) $(live_id)" "$b $b"
	assert_eq "$(state rejected)" "$(release_sha_of "$c")"
	run_deploy test --resume
	assert_rc 0
	run_deploy test --force
	assert_rc 0
	c2=$(state deployed)
	assert_eq "$(release_sha_of "$c2")" "$(release_sha_of "$c")"
	rejected=$(state rejected)
	run_deploy test --rollback "$c"
	assert_rc 0
	assert_eq "$(state deployed)" "$c"
	assert_eq "$(state rejected)" "$rejected"
	reset_app
	deploy_ok >/dev/null
	run_deploy test --rollback
	assert_rc 1
	assert_grep "$OUT" 'no previous release'
	assert_no_file "$APP_ROOT/state/HOLD"
}

t_manual_rollback_fail() {
	write_conf
	make_deploy
	local a b
	a=$(deploy_ok)
	origin_commit app.js v2 >/dev/null
	b=$(deploy_ok)
	touch "$APP_ROOT/releases/$a/fail-restart.app@1.service"
	run_deploy test --rollback
	assert_rc 1
	assert_grep "$APP_ROOT/state/journal" "^op=rollback phase=held old=$a new=$b .* failed=rolling-back:app@1\.service reason="
	assert_file "$APP_ROOT/state/HOLD"
	assert_eq "$(state deployed)" "$b"
	clear_hold
	run env DIE_AT='write:journal#2' "$BASH" "$CASE_DIR/deploy.sh" test --rollback
	assert_rc 137
	assert_grep "$APP_ROOT/state/journal" '^op=rollback phase=held '
	assert_eq "$(state HOLD)" "manual rollback to $a"
	run_deploy test --tick
	assert_rc 0
	assert_grep "$OUT" 'held: manual rollback'
	assert_eq "$(state HOLD)" "manual rollback to $a"
}

t_manual_rollback_points() {
	write_conf
	make_deploy
	local point a b bsha
	for point in write:HOLD 'tmp:journal#1' 'write:unit.app@1.service#1' 'write:journal#1' switch:swapped \
		restarted:app@1.service write:deployed write:rejected 'tmp:journal#2'; do
		reset_app
		a=$(deploy_ok)
		bsha=$(origin_commit app.js "$point")
		b=$(deploy_ok)
		run env DIE_AT="$point" "$BASH" "$CASE_DIR/deploy.sh" test --rollback
		[[ "$RC" == 137 ]] || fail "$point: expected a kill, got $RC: $(<"$OUT")"
		assert_eq "$(state HOLD)" "manual rollback to $a"
		case "$point" in
		write:HOLD | tmp:journal#1)
			assert_grep "$APP_ROOT/state/journal" '^op=deploy phase=done '
			assert_eq "$(state deployed) $(live_id)" "$b $b"
			assert_eq "$(restarts | wc -w)" 4
			run_deploy test --deploy
			assert_rc 0
			assert_grep "$OUT" 'held: manual rollback'
			assert_no_grep "$OUT" 'recover'
			assert_eq "$(state deployed) $(live_id)" "$b $b"
			;;
		*)
			assert_grep "$APP_ROOT/state/journal" "^op=rollback phase=rolling-back old=$a new=$b "
			run_deploy test --tick
			assert_rc 0
			assert_grep "$OUT" "recovering interrupted rollback to $a"
			assert_grep "$OUT" "recovered interrupted manual rollback to $a"
			assert_eq "$(state deployed) $(live_id)" "$a $a"
			assert_eq "$(running app@1.service) $(running app@2.service)" "$a $a"
			assert_eq "$(state unit.app@1.service) $(state unit.app@2.service)" "$a $a"
			assert_eq "$(state rejected)" "$bsha"
			assert_grep "$APP_ROOT/state/journal" "^op=rollback phase=done old=$a new=$b "
			assert_eq "$(state HOLD)" "manual rollback to $a"
			;;
		esac
		assert_noop_rerun
	done
	reset_app
	a=$(deploy_ok)
	origin_commit app.js double >/dev/null
	deploy_ok >/dev/null
	run env DIE_AT=restarted:app@1.service "$BASH" "$CASE_DIR/deploy.sh" test --rollback
	assert_rc 137
	run env DIE_AT=switch:swapped "$BASH" "$CASE_DIR/deploy.sh" test --tick
	assert_rc 137
	run_deploy test --tick
	assert_rc 0
	assert_eq "$(state deployed) $(live_id)" "$a $a"
	assert_noop_rerun
}

t_resume_validation() {
	write_conf
	make_deploy
	local a d n nsha n2 point
	a=$(deploy_ok)
	origin_commit app.js v2 >/dev/null
	d=$(deploy_ok)
	write_conf 'post_switch() { exit 4; }'
	nsha=$(origin_commit app.js v3)
	run_deploy test --deploy
	assert_rc 1
	n=$(journal_new)
	assert_resume_refused 'current'
	run env DIE_AT=write:HOLD "$BASH" "$CASE_DIR/deploy.sh" test --rollback
	assert_rc 137
	assert_resume_refused 'current'
	write_conf
	run_deploy test --rollback
	assert_rc 0
	assert_eq "$(state deployed) $(live_id)" "$a $a"
	assert_eq "$(state rejected)" "$nsha"
	assert_grep "$APP_ROOT/state/journal" "^op=rollback phase=done old=$a new=$n "
	run_deploy test --resume
	assert_rc 0
	write_conf 'post_switch() { exit 4; }'
	origin_commit app.js v4 >/dev/null
	run_deploy test --deploy
	assert_rc 1
	n2=$(journal_new)
	write_conf
	run_deploy test --rollback "$n2"
	assert_rc 0
	assert_eq "$(state deployed) $(live_id)" "$n2 $n2"
	assert_eq "$(state unit.app@1.service) $(state unit.app@2.service)" "$n2 $n2"
	run_deploy test --resume
	assert_rc 0
	run_deploy test --hold x
	echo "$n2 $a" >"$APP_ROOT/state/unit.app@2.service"
	assert_resume_refused 'state/unit\.app@2\.service'
	echo "$n2" >"$APP_ROOT/state/unit.app@2.service"
	echo "$a" >"$APP_ROOT/state/unit.ghost.service"
	run_deploy test --resume
	assert_rc 0
	assert_grep "$OUT" 'WARN state/unit\.ghost\.service is stale'
	assert_no_file "$APP_ROOT/state/HOLD"

	run env DIE_AT=switch:swapped "$BASH" "$CASE_DIR/deploy.sh" test --rollback "$d"
	assert_rc 137
	run_deploy test --resume
	assert_rc 0
	assert_grep "$OUT" "recovered interrupted manual rollback to $d"
	assert_eq "$(state HOLD)" "manual rollback to $d"
	run_deploy test --resume
	assert_rc 0
	assert_no_file "$APP_ROOT/state/HOLD"

	for point in switch:swapped restart:app@1.service importing; do
		reset_app
		if [[ "$point" == importing ]]; then
			write_conf 'post_switch() { exit 4; }'
			run_deploy test --deploy
			assert_rc 1
			write_conf
		else
			die_at "$point"
			run_deploy test --deploy
			assert_rc 1
		fi
		assert_grep "$APP_ROOT/state/journal" '^op=deploy phase=held old=- '
		assert_resume_refused .
	done
}

t_db_newer_warning() {
	write_conf
	make_deploy
	local a bsha
	a=$(deploy_ok)
	bsha=$(origin_commit app.js v2)
	deploy_ok >/dev/null
	echo "$bsha" >"$APP_ROOT/state/db_imported"
	run_deploy test --rollback
	assert_rc 0
	assert_grep "$OUT" "WARN the DB was imported at ${bsha:0:12}"
	run_deploy test --resume
	assert_rc 0
	assert_grep "$OUT" "WARN the DB was imported at ${bsha:0:12}"
	release_sha_of "$a" >"$APP_ROOT/state/db_imported"
	run_deploy test --rollback "$a"
	assert_rc 0
	assert_no_grep "$OUT" 'DB was imported'
}

t_status_full() {
	write_conf
	make_deploy
	local a b before
	a=$(deploy_ok)
	origin_commit app.js v2 >/dev/null
	b=$(deploy_ok)
	touch "$APP_ROOT/releases/$b/fail-restart.app@1.service"
	origin_commit health.app@1.service 500 >/dev/null
	run_deploy test --deploy
	assert_rc 1
	assert_held 'rolling-back:app@1\.service'
	echo "$a" >"$APP_ROOT/state/unit.ghost.service"
	touch "$APP_ROOT/state/step.x"
	hold_lock
	before=$(find "$APP_ROOT" -printf '%p %s %m %T@\n' | sort)
	run_deploy test --status
	assert_rc 0
	assert_eq "$(find "$APP_ROOT" -printf '%p %s %m %T@\n' | sort)" "$before" "status changed files"
	release_lock
	assert_grep "$OUT" '^held: rollback to .* failed'
	assert_grep "$OUT" '^journal: op=deploy phase=held '
	assert_grep "$OUT" "^current: $b$"
	assert_grep "$OUT" "^deployed: $b \([0-9a-f]{12}\)$"
	assert_grep "$OUT" "^last_good: $b$"
	assert_grep "$OUT" "^previous: $a$"
	assert_grep "$OUT" '^rejected: -$'
	assert_grep "$OUT" '^last_poll: [0-9]+'
	assert_grep "$OUT" '^unit app@1\.service: .* \(unresolved: [0-9]+ candidates\)$'
	assert_grep "$OUT" "^unit ghost\.service: $a \(stale: not in SERVICES\)$"
	echo garbage >"$APP_ROOT/state/deployed"
	chmod 000 "$APP_ROOT/state/last_good"
	ln -sfn "$CASE_DIR/nonexistent" "$APP_ROOT/state/previous"
	run_deploy test --status
	assert_rc 0
	assert_grep "$OUT" '^deployed: invalid$'
	assert_grep "$OUT" '^last_good: unreadable$'
	assert_grep "$OUT" '^previous: unreadable$'
	chmod 644 "$APP_ROOT/state/last_good"
}

t_webhook_alerts() {
	local url=https://hooks.example.invalid/T0/fake-token host='' expect='' i hex c e id content f
	write_conf "$(webhook_conf "$url")"
	make_deploy
	for i in {1..31} 127; do
		printf -v hex '%02x' "$i"
		printf -v c '%b' "\\x$hex"
		printf -v e '\\u%04x' "$i"
		host+=$c expect+=$e
	done
	host+='"\é' expect+='\"\\é'
	run env HOSTNAME="$host" "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 0
	id=$(state deployed)
	grep -Fxq -- "{\"text\":\"[INFO] $expect test: deployed $id ($(release_sha_of "$id" | cut -c1-12))\"}" "$STUB_STATE/alerts" ||
		fail "posted body mismatch: $(cat -A "$STUB_STATE/alerts")"
	assert_eq "$(<"$STUB_STATE/alert_url")" "$url"
	for f in "$STUB_LOG" "$OUT" "$STUB_STATE/journal.log"; do assert_no_grep "$f" 'fake-token'; done

	: >"$CASE_DIR/all.out"
	run_deploy test --hold 'password=hunter2'
	assert_rc 0
	assert_eq "$(state HOLD)" 'password=___'
	cat "$OUT" >>"$CASE_DIR/all.out"
	run_deploy test --tick
	assert_grep "$OUT" 'alert suppressed'
	cat "$OUT" >>"$CASE_DIR/all.out"
	echo "$(($(date +%s) - 3601))" >"$APP_ROOT/state/alerted_hold_at"
	run_deploy test --tick
	cat "$OUT" >>"$CASE_DIR/all.out"
	# HOLD stores the sanitized reason; alerts mask again on the way out, so logs and posts show ***.
	assert_eq "$(posted '\[CRIT\] .*held: password=\*\*\*')" 1
	assert_grep "$CASE_DIR/all.out" 'password=\*\*\*'
	for f in "$CASE_DIR/all.out" "$STUB_STATE/journal.log" "$STUB_STATE/alerts" "$STUB_LOG"; do
		assert_no_grep "$f" 'hunter2'
		assert_no_grep "$f" 'fake-token'
	done

	for content in 'ftp://hooks.example.invalid/x' $'https://a.invalid/x\nhttps://b.invalid/y' 'https://a.invalid/x"y'; do
		printf '%s\n' "$content" >"$CASE_DIR/webhook"
		rm -f "$STUB_STATE/alerts"
		run_deploy test --hold x
		assert_rc 0
		assert_grep "$OUT" 'webhook skipped'
		assert_no_file "$STUB_STATE/alerts"
	done
	printf '%s\n' "$url" >"$CASE_DIR/webhook"
	echo 7 >"$STUB_STATE/curl_alert.seq"
	run_deploy test --hold y
	assert_rc 0
	assert_grep "$OUT" 'webhook delivery failed \(rc 7\)'
}

t_hold_realert() {
	write_conf "$(webhook_conf)"
	make_deploy
	echo 500 >"$STUB_STATE/curl_force"
	run_deploy test --deploy
	assert_rc 1
	assert_eq "$(posted '\[CRIT\]')" 1
	for _ in 1 2; do
		run_deploy test --tick
		assert_rc 0
		assert_grep "$OUT" 'alert suppressed'
	done
	assert_eq "$(posted '\[CRIT\]')" 1
	echo "$(($(date +%s) - 3601))" >"$APP_ROOT/state/alerted_hold_at"
	run_deploy test --tick
	assert_rc 0
	assert_eq "$(posted '\[CRIT\]')" 2
	tail -n 1 "$STUB_STATE/alerts" | grep -q 'held: first deploy' || fail "re-alert body: $(tail -n 1 "$STUB_STATE/alerts")"
}

t_hook_masks_secrets() {
	write_conf "$(webhook_conf)" 'post_switch() { echo "password=hunter2 token: abc123 https://u:p@h.invalid/x"; exit 1; }'
	make_deploy
	local f
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	assert_grep "$OUT" 'password=\*\*\*'
	assert_eq "$(posted '\[CRIT\]')" 1
	for f in "$OUT" "$STUB_STATE/journal.log" "$STUB_STATE/alerts" "$STUB_LOG"; do
		assert_no_grep "$f" 'hunter2|abc123|u:p@'
	done
}

# ---------- phase h: MySQL dump-import hook, --import-db, --db-baseline ----------

# Print the conf lines that wire up the DB hook (creates the placeholder cnf, never read by the tool).
db_conf() {
	: >"$ETC/test-db.cnf"
	printf 'source %q\n' "$ROOT_DIR/hooks/mysql-dump-import.sh"
	echo 'DB_DUMP_DIR=db/dumps'
	echo 'DB_DUMP_FILES="db/dumps/schema.sql db/dumps/seed.sql"'
	echo 'DB_BACKUP_SCHEMAS="my_db other_db"'
	printf 'DB_CNF=%q\n' "$ETC/test-db.cnf"
	echo 'post_switch() { mysql_dump_import; }'
}

# Commit the two fixture dumps to origin.
db_origin() {
	origin_commit db/dumps/schema.sql 'CREATE TABLE a (c varchar(9)) COLLATE utf8mb4_0900_ai_ci;' >/dev/null
	origin_commit db/dumps/seed.sql "INSERT INTO a VALUES ('x');" >/dev/null
}

# Print how many stub calls match <regex>.
calls() { grep -cE -- "$1" "$STUB_LOG" || true; }

# Print the backup file names, sorted.
backups() { find "$APP_ROOT/shared/db-backups" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | sort; }

# Set state/db_imported to the sha of release <id>.
baseline_at() { release_sha_of "$1" >"$APP_ROOT/state/db_imported"; }

# Put a fake slow mysql first on the step PATH: records its process group, then sleeps.
slow_mysql() {
	printf '#!/bin/bash\nps -o pgid= -p $$ > %q\nsleep 30\n' "$CASE_DIR/mysqlpg" >"$CASE_DIR/node/bin/mysql"
	chmod +x "$CASE_DIR/node/bin/mysql"
}

# Start deploy.sh <mode> in its own process group, wait until the slow mysql runs, kill both groups.
kill_mid_import() {
	local pid mysqlpg
	setsid "$BASH" "$CASE_DIR/deploy.sh" test "$1" >"$CASE_DIR/killed.out" 2>&1 &
	pid=$!
	wait_for "$CASE_DIR/mysqlpg" '[0-9]'
	mysqlpg=$(tr -d ' ' <"$CASE_DIR/mysqlpg")
	kill -KILL -- "-$pid" "-$mysqlpg"
	wait "$pid" 2>/dev/null || true
	rm -f "$CASE_DIR/node/bin/mysql" "$CASE_DIR/mysqlpg"
}

t_db_conf_validation() {
	make_deploy
	assert_conf_ok "$(db_conf)"
	assert_conf_refused DB_CNF "$(db_conf)" 'DB_CNF='
	assert_conf_refused DB_CNF "$(db_conf)" 'DB_CNF=relative.cnf'
	assert_conf_refused DB_CNF "$(db_conf)" "DB_CNF=$CASE_DIR/missing.cnf"
	assert_conf_refused DB_DUMP_DIR "$(db_conf)" 'DB_DUMP_DIR='
	assert_conf_refused DB_DUMP_FILES "$(db_conf)" 'DB_DUMP_FILES='
	assert_conf_refused DB_DUMP_FILES "$(db_conf)" 'DB_DUMP_FILES="db/dumps/schema.sql other/seed.sql"'
	assert_conf_refused DB_BACKUP_SCHEMAS "$(db_conf)" 'DB_BACKUP_SCHEMAS='
	assert_conf_refused DB_BACKUP_SCHEMAS "$(db_conf)" 'DB_BACKUP_SCHEMAS="my_db -x"'
	assert_conf_ok 'DB_CNF=relative.cnf' 'DB_BACKUP_SCHEMAS="-x"'
	# A function exported by the caller must not pass for the sourced hook.
	write_conf
	# shellcheck disable=SC2317 # runs only if deploy.sh wrongly imports it
	mysql_dump_import() { echo fake; }
	export -f mysql_dump_import
	run_deploy test --import-db
	export -n -f mysql_dump_import
	assert_rc 1
	assert_grep "$OUT" 'does not source .*mysql-dump-import\.sh'
	assert_no_grep "$OUT" fake
}

t_db_unknown_baseline() {
	db_origin
	write_conf "$(db_conf)"
	make_deploy
	deploy_ok >/dev/null
	assert_grep "$OUT" 'WARN baseline unknown: restore the DB, then --db-baseline <sha>, or run --import-db'
	assert_eq "$(calls '^mysql')" 0
	assert_no_file "$APP_ROOT/state/db_imported"
	assert_grep "$APP_ROOT/state/journal" ' phase=done '
}

t_db_unchanged_skips() {
	db_origin
	write_conf "$(db_conf)"
	make_deploy
	local a
	a=$(deploy_ok)
	baseline_at "$a"
	origin_commit app.js v2 >/dev/null
	: >"$STUB_LOG"
	deploy_ok >/dev/null
	assert_grep "$OUT" 'skip: no dump changes since '
	assert_eq "$(calls '^mysql')" 0
	assert_eq "$(state db_imported)" "$(release_sha_of "$a")"
}

t_db_changed_imports() {
	db_origin
	write_conf "$(db_conf)"
	make_deploy
	local a b new cnf="$ETC/test-db.cnf" dir="$APP_ROOT/shared/db-backups" file
	a=$(deploy_ok)
	baseline_at "$a"
	: >"$STUB_LOG"
	new=$(origin_commit db/dumps/seed.sql "INSERT INTO a VALUES ('y');")
	b=$(deploy_ok)
	assert_eq "$(grep '^mysqldump' "$STUB_LOG")" \
		"mysqldump --defaults-extra-file=$cnf --single-transaction --no-tablespaces --routines --events --databases my_db other_db"
	assert_eq "$(grep '^mysql ' "$STUB_LOG")" "mysql --defaults-extra-file=$cnf"$'\n'"mysql --defaults-extra-file=$cnf"
	assert_eq "$(<"$STUB_STATE/mysql.in")" \
		"CREATE TABLE a (c varchar(9)) COLLATE utf8mb4_0900_ai_ci;"$'\n'"INSERT INTO a VALUES ('y');"
	assert_eq "$(backups | wc -l)" 1
	file="$dir/$(backups)"
	[[ "$(backups)" =~ ^[0-9]{8}T[0-9]{6}Z-[A-Za-z0-9]{6}\.sql\.gz$ ]] || fail "backup name: $(backups)"
	assert_eq "$(stat -c %a "$file")" 600
	assert_eq "$(stat -c %a "$dir")" 700
	gzip -t "$file" || fail "backup is not valid gzip"
	gzip -dc "$file" | grep -q 'stub dump' || fail "backup lacks the dump"
	assert_eq "$(state db_imported)" "$new"
	assert_eq "$(state deployed)" "$b"
	assert_grep "$APP_ROOT/state/journal" ' phase=done .* hook=yes '
	assert_grep "$OUT" 'imported 2 dump file'
	assert_eq "$(find "$dir" "$APP_ROOT/state" -name '.partial.*' -o -name 'step.*' | wc -l)" 0
}

t_db_sed_and_keep3() {
	db_origin
	write_conf "$(db_conf)" "DB_SED='s/utf8mb4_0900_ai_ci/utf8mb4_general_ci/g'"
	make_deploy
	local a dir="$APP_ROOT/shared/db-backups" seed
	a=$(deploy_ok)
	baseline_at "$a"
	mkdir -p "$dir"
	for seed in 20200101T000000Z-aaaaaa 20200102T000000Z-bbbbbb 20200103T000000Z-cccccc; do echo old >"$dir/$seed.sql.gz"; done
	origin_commit db/dumps/schema.sql 'CREATE TABLE a (c int) COLLATE utf8mb4_0900_ai_ci;' >/dev/null
	deploy_ok >/dev/null
	assert_grep "$STUB_STATE/mysql.in" 'COLLATE utf8mb4_general_ci;'
	assert_no_grep "$STUB_STATE/mysql.in" '0900'
	assert_eq "$(backups | wc -l)" 3
	assert_eq "$(backups | head -n 2 | paste -sd' ' -)" "20200102T000000Z-bbbbbb.sql.gz 20200103T000000Z-cccccc.sql.gz"
	# Odd names that sort after the new backup must not evict it.
	rm -f "$dir"/*
	for seed in 99991231T235959Z-aaaaaa 99991231T235959Z-bbbbbb 99991231T235959Z-cccccc; do echo old >"$dir/$seed.sql.gz"; done
	origin_commit db/dumps/schema.sql 'CREATE TABLE a (c bigint);' >/dev/null
	deploy_ok >/dev/null
	assert_eq "$(backups | wc -l)" 3
	assert_no_file "$dir/99991231T235959Z-aaaaaa.sql.gz"
	assert_eq "$(backups | grep -vc '^9999')" 1
}

t_db_import_fails_holds() {
	db_origin
	write_conf "$(db_conf)"
	make_deploy
	local a
	a=$(deploy_ok)
	baseline_at "$a"
	printf '0\n1\n' >"$STUB_STATE/mysql.seq"
	: >"$STUB_LOG"
	origin_commit db/dumps/seed.sql "INSERT INTO a VALUES ('y');" >/dev/null
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	[[ "$(live_id)" != "$a" ]] || fail "link should stay on the new release"
	assert_eq "$(calls '^systemctl restart')" 0
	assert_eq "$(state db_imported)" "$(release_sha_of "$a")"
	assert_grep "$STUB_STATE/journal.log" '\[CRIT\]'
	: >"$STUB_LOG"
	run_deploy test --deploy
	assert_rc 0
	assert_eq "$(calls '^mysql')" 0
}

# Put a fake sync first on the step PATH: logs "sync <args>" to the stub log, fails when its args match the ERE in
# $STUB_STATE/sync_fail.
fake_sync() {
	cat >"$CASE_DIR/node/bin/sync" <<'SYNC'
#!/bin/bash
printf 'sync %s\n' "$*" >>"$STUB_LOG"
if [[ -s "$STUB_STATE/sync_fail" ]] && grep -qE -f "$STUB_STATE/sync_fail" <<<"$*"; then exit 1; fi
exit 0
SYNC
	chmod +x "$CASE_DIR/node/bin/sync"
}

t_db_backup_synced() {
	db_origin
	write_conf "$(db_conf)"
	make_deploy
	local a dir="$APP_ROOT/shared/db-backups" file_sync dir_sync import pattern
	a=$(deploy_ok)
	baseline_at "$a"
	fake_sync
	: >"$STUB_LOG"
	origin_commit db/dumps/seed.sql "INSERT INTO a VALUES ('y');" >/dev/null
	deploy_ok >/dev/null
	file_sync=$(grep -nE "^sync -- $dir/\.partial\.[A-Za-z0-9]{6}\$" "$STUB_LOG" | head -n 1 | cut -d: -f1 || true)
	dir_sync=$(grep -nE "^sync -- $dir\$" "$STUB_LOG" | head -n 1 | cut -d: -f1 || true)
	import=$(grep -n '^mysql ' "$STUB_LOG" | head -n 1 | cut -d: -f1 || true)
	[[ -n "$file_sync" && -n "$dir_sync" && -n "$import" ]] || fail "missing sync or import: $(<"$STUB_LOG")"
	((file_sync < dir_sync && dir_sync < import)) || fail "backup not synced before import: $(<"$STUB_LOG")"
	for pattern in '\.partial\.' 'db-backups$'; do
		clear_hold
		printf '%s\n' "$pattern" >"$STUB_STATE/sync_fail"
		origin_commit db/dumps/seed.sql "INSERT INTO a VALUES ('$pattern');" >/dev/null
		: >"$STUB_LOG"
		run_deploy test --deploy
		assert_rc 1
		assert_held importing
		assert_grep "$OUT" 'cannot sync the backup'
		assert_eq "$(calls '^mysql ')" 0 "import after failed sync ($pattern)"
	done
}

t_db_backup_fails_holds() {
	db_origin
	write_conf "$(db_conf)"
	make_deploy
	local a dir="$APP_ROOT/shared/db-backups"
	a=$(deploy_ok)
	baseline_at "$a"
	echo 2 >"$STUB_STATE/mysqldump.seq"
	origin_commit db/dumps/seed.sql "INSERT INTO a VALUES ('y');" >/dev/null
	: >"$STUB_LOG"
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	assert_eq "$(calls '^mysql ')" 0
	assert_eq "$(backups | wc -l)" 0
	# Not enough free space for twice the last backup: no dump attempted.
	clear_hold
	head -c 1000 /dev/zero >"$dir/20200101T000000Z-aaaaaa.sql.gz"
	printf '#!/bin/sh\nprintf " Avail\\n1500\\n"\n' >"$CASE_DIR/node/bin/df"
	chmod +x "$CASE_DIR/node/bin/df"
	: >"$STUB_LOG"
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	assert_grep "$OUT" 'not enough free space'
	assert_eq "$(calls '^mysql')" 0
	assert_eq "$(backups)" 20200101T000000Z-aaaaaa.sql.gz
}

t_db_refusals_hold() {
	db_origin
	write_conf "$(db_conf)"
	make_deploy
	local a
	a=$(deploy_ok)
	echo garbage >"$APP_ROOT/state/db_imported"
	origin_commit db/dumps/seed.sql "INSERT INTO a VALUES ('y');" >/dev/null
	: >"$STUB_LOG"
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	assert_grep "$OUT" 'db_imported is invalid'
	assert_eq "$(calls '^mysql')" 0
	# A baseline sha repo.git doesn't have: the diff fails, which holds rather than guessing.
	clear_hold
	printf '%040d\n' 0 >"$APP_ROOT/state/db_imported"
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	assert_eq "$(calls '^mysql')" 0
	# A dump that is a repo symlink to a file outside the release is refused before the DB is touched.
	clear_hold
	baseline_at "$a"
	echo 'SECRET-CONTENT' >"$CASE_DIR/outside.sql"
	ln -sfn "$CASE_DIR/outside.sql" "$ORIGIN/db/dumps/seed.sql"
	git -C "$ORIGIN" add db/dumps/seed.sql
	git -C "$ORIGIN" commit -q -m symlink
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	assert_grep "$OUT" 'db/dumps/seed\.sql'
	assert_no_grep "$OUT" SECRET-CONTENT
	assert_eq "$(calls '^mysql')" 0
}

t_db_kill_during_import() {
	db_origin
	write_conf "$(db_conf)"
	make_deploy
	local a
	a=$(deploy_ok)
	baseline_at "$a"
	origin_commit db/dumps/seed.sql "INSERT INTO a VALUES ('y');" >/dev/null
	slow_mysql
	kill_mid_import --deploy
	assert_grep "$APP_ROOT/state/journal" ' phase=importing '
	: >"$STUB_LOG"
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	assert_eq "$(calls '^mysql')" 0
	assert_eq "$(state db_imported)" "$(release_sha_of "$a")"
	assert_noop_rerun
}

t_import_db_mode() {
	db_origin
	write_conf "$(db_conf)"
	make_deploy
	local a b
	run_deploy test --import-db
	assert_rc 1
	assert_grep "$OUT" 'nothing to import'
	assert_no_file "$APP_ROOT/state/HOLD"
	a=$(deploy_ok)
	baseline_at "$a"
	: >"$STUB_LOG"
	run_deploy test --import-db
	assert_rc 0
	assert_eq "$(calls '^mysqldump')" 1
	assert_eq "$(calls '^mysql ')" 2
	assert_eq "$(state db_imported)" "$(release_sha_of "$a")"
	assert_eq "$(state HOLD)" "import-db of $a"
	assert_grep "$STUB_STATE/journal.log" "\[INFO\] .*DB imported from $a .*held until --resume"
	run_deploy test --resume
	assert_rc 0
	assert_no_file "$APP_ROOT/state/HOLD"
	# Failure: held with the reason, CRIT.
	echo 1 >"$STUB_STATE/mysql.seq"
	run_deploy test --import-db
	assert_rc 1
	assert_grep "$APP_ROOT/state/HOLD" "^import-db of $a failed"
	assert_grep "$STUB_STATE/journal.log" "\[CRIT\] .*import-db of $a failed"
	run_deploy test --resume
	assert_rc 0
	# A deploy held at importing: --import-db imports the new (current) release, then roll forward and resume.
	echo 1 >"$STUB_STATE/mysql.seq"
	origin_commit db/dumps/seed.sql "INSERT INTO a VALUES ('y');" >/dev/null
	run_deploy test --deploy
	assert_rc 1
	assert_held importing
	b=$(live_id)
	[[ "$b" != "$a" ]] || fail "link should be on the new release"
	run_deploy test --import-db
	assert_rc 0
	assert_eq "$(state db_imported)" "$(release_sha_of "$b")"
	run_deploy test --rollback "$b"
	assert_rc 0
	run_deploy test --resume
	assert_rc 0
	assert_eq "$(state deployed)" "$b"
}

t_import_db_crash() {
	db_origin
	write_conf "$(db_conf)"
	make_deploy
	local a
	a=$(deploy_ok)
	baseline_at "$a"
	: >"$STUB_LOG"
	run env DIE_AT=write:HOLD "$BASH" "$CASE_DIR/deploy.sh" test --import-db
	assert_rc 137
	assert_file "$APP_ROOT/state/HOLD"
	assert_eq "$(calls '^mysql')" 0
	run_deploy test --resume
	assert_rc 0
	slow_mysql
	kill_mid_import --import-db
	assert_file "$APP_ROOT/state/HOLD"
	: >"$STUB_LOG"
	origin_commit app.js v2 >/dev/null
	run_deploy test --deploy
	assert_rc 0
	assert_grep "$OUT" "held: import-db of $a"
	assert_eq "$(calls '^mysql')" 0
	assert_eq "$(state deployed)" "$a"
}

t_db_baseline_mode() {
	db_origin
	write_conf "$(db_conf)"
	make_deploy
	local tip
	deploy_ok >/dev/null
	tip=$(origin_tip)
	run_deploy test --db-baseline "$(printf '%040d' 0)"
	assert_rc 1
	assert_grep "$OUT" 'not in repo\.git'
	assert_no_file "$APP_ROOT/state/db_imported"
	run_deploy test --db-baseline "${tip:0:10}"
	assert_rc 0
	assert_grep "$OUT" "db_imported set to ${tip:0:12}"
	assert_eq "$(state db_imported)" "$tip"
	assert_no_file "$APP_ROOT/state/HOLD"
	origin_commit app.js v2 >/dev/null
	: >"$STUB_LOG"
	deploy_ok >/dev/null
	assert_grep "$OUT" 'skip: no dump changes'
	assert_eq "$(calls '^mysql')" 0
}

# ---------- phase i: install.sh, units, examples, pinned data ----------

# Copy install.sh and what it installs into $CASE_DIR/src with test seams patched: fake root prefix, caller as
# trusted owner, fault hook. Fake root (id -u = 0) is switched on; $CASE_DIR/srv holds app roots.
make_install() {
	local src="$CASE_DIR/src"
	[[ -f "$ROOT_DIR/install.sh" ]] || fail "make_install: $ROOT_DIR/install.sh not found"
	mkdir -p "$src" "$CASE_DIR/root" "$CASE_DIR/srv" "$CASE_DIR/tmpdir"
	cp -R "$ROOT_DIR"/{deploy.sh,vm-autodeploy,hooks,systemd,examples,known_hosts,node-versions.sha256} "$src/"
	# shellcheck disable=SC2016 # $1 and $$ are meant literally in the patched hook
	sed -e "s|^PREFIX=\$|PREFIX=$CASE_DIR/root|" \
		-e "s|^TRUSTED_UID=0\$|TRUSTED_UID=$TEST_UID|" \
		-e 's|^test_hook() { :; }$|test_hook() { [[ ${DIE_AT:-} == "$1" ]] \&\& kill -9 $$; [[ ${FAIL_AT:-} != "$1" ]]; }|' \
		"$ROOT_DIR/install.sh" >"$src/install.sh"
	grep -qx "PREFIX=$CASE_DIR/root" "$src/install.sh" || fail "make_install: PREFIX seam not patched"
	grep -qx "TRUSTED_UID=$TEST_UID" "$src/install.sh" || fail "make_install: TRUSTED_UID seam not patched"
	grep -q 'DIE_AT' "$src/install.sh" || fail "make_install: test_hook seam not patched"
	echo 0 >"$STUB_STATE/uid"
	export TMPDIR="$CASE_DIR/tmpdir"
}

# Run the patched install.sh with the given args.
run_install() { run "$BASH" "$CASE_DIR/src/install.sh" "$@"; }

# Print "<uid> <mode>" of <path> (the uid the chown stub recorded, if any).
own_mode() { stat -c '%u %a' -- "$1"; }

# Print every path, mode and type under the fake root and srv (what a refused install must leave alone).
fs_snapshot() { find "$CASE_DIR/root" "$CASE_DIR/srv" -printf '%p %m %y\n' | sort; }

# Assert `install.sh <args>` exits 1 with /<regex>/ and touches nothing: no useradd, no chown, same filesystem.
assert_install_refused() {
	local regex=$1 before
	shift
	before=$(fs_snapshot)
	: >"$STUB_LOG"
	run_install "$@"
	[[ "$RC" == 1 ]] || fail "[$*]: expected rc 1, got $RC: $(<"$OUT")"
	grep -qE -- "$regex" "$OUT" || fail "[$*]: no /$regex/ in: $(<"$OUT")"
	assert_eq "$(calls '^useradd')" 0 "[$*] useradd calls"
	assert_eq "$(calls '^chown')" 0 "[$*] chown calls"
	assert_eq "$(fs_snapshot)" "$before" "[$*] changed the filesystem"
}

t_install_usage() {
	make_install
	local args long
	long=$(printf 'a%.0s' {1..26})
	for args in "" "bogus" "tool extra" "node" "node 22.1" "node v22" "node v22.1.0 extra" "project" "project p" \
		"project p --app-root" "project p --root /srv/p" "project Bad_Name --app-root /srv/p" \
		"project p --app-root srv/p" "project $long --app-root /srv/p" "project p --app-root /a/../b" \
		"project p --app-root /a/./b" "project p --app-root /" "project p --app-root /a/"; do
		# shellcheck disable=SC2086 # word splitting intended
		run_install $args
		[[ "$RC" == 64 ]] || fail "args [$args]: expected 64, got $RC: $(<"$OUT")"
	done
	assert_grep "$OUT" 'usage'
	run_install project p --app-root '/a/$(id)'
	assert_rc 64
	run_install project p --app-root '/a b'
	assert_rc 64
	assert_eq "$(find "$CASE_DIR/root" "$CASE_DIR/srv" -mindepth 1 | wc -l)" 0
	rm "$STUB_STATE/uid"
	run_install tool
	assert_rc 1
	assert_grep "$OUT" 'root'
	run_install project p --app-root "$CASE_DIR/srv/p"
	assert_rc 1
	assert_eq "$(find "$CASE_DIR/root" "$CASE_DIR/srv" -mindepth 1 | wc -l)" 0
	assert_eq "$(calls '^useradd')" 0
}

t_install_tool() {
	make_install
	local r="$CASE_DIR/root" pair dst mode src dir
	run_install tool
	assert_rc 0
	for pair in "opt/vm-autodeploy/deploy.sh 755 deploy.sh" \
		"opt/vm-autodeploy/hooks/mysql-dump-import.sh 644 hooks/mysql-dump-import.sh" \
		"opt/vm-autodeploy/node-versions.sha256 644 node-versions.sha256" \
		"etc/vm-autodeploy/known_hosts 644 known_hosts" \
		"etc/systemd/system/vm-autodeploy@.service 644 systemd/vm-autodeploy@.service" \
		"etc/systemd/system/vm-autodeploy@.timer 644 systemd/vm-autodeploy@.timer"; do
		read -r dst mode src <<<"$pair"
		assert_eq "$(stat -c %a "$r/$dst")" "$mode" "$dst mode"
		cmp -s "$r/$dst" "$CASE_DIR/src/$src" || fail "$dst differs from $src"
	done
	for dir in opt opt/vm-autodeploy opt/vm-autodeploy/hooks etc etc/vm-autodeploy etc/vm-autodeploy/keys \
		etc/systemd/system; do
		assert_eq "$(stat -c %a "$r/$dir")" 755 "$dir mode"
	done
	assert_grep "$STUB_LOG" '^systemctl daemon-reload$'
	echo '# upgraded' >>"$CASE_DIR/src/deploy.sh"
	run_install tool
	assert_rc 0
	cmp -s "$r/opt/vm-autodeploy/deploy.sh" "$CASE_DIR/src/deploy.sh" || fail "rerun did not upgrade deploy.sh"
	assert_eq "$(find "$r" -name '.*' | wc -l)" 0 "leftover temp files"
	assert_eq "$(calls '^systemctl daemon-reload$')" 2
}

t_install_project() {
	make_install
	local app="$CASE_DIR/srv/p" r="$CASE_DIR/root" du=$((TEST_UID + 2)) key conf sums dropin
	dropin="$r/etc/systemd/system/vm-autodeploy@p.service.d/app-root.conf"
	key="$r/etc/vm-autodeploy/keys/p"
	conf="$r/etc/vm-autodeploy/p.conf"
	run_install project p --app-root "$app"
	assert_rc 0
	assert_grep "$STUB_LOG" "^useradd --system --user-group --shell /usr/sbin/nologin --home-dir $app/home --no-create-home deploy-p\$"
	assert_grep "$STUB_LOG" '^useradd --system --user-group --shell /usr/sbin/nologin --home-dir /nonexistent --no-create-home svc-p$'
	assert_eq "$(own_mode "$app")" "$du 755" "app root"
	assert_eq "$(own_mode "$app/releases")" "$du 755" "releases"
	assert_eq "$(own_mode "$app/state")" "$du 750" "state"
	assert_eq "$(own_mode "$app/home")" "$du 700" "home"
	assert_eq "$(own_mode "$app/shared")" "$TEST_UID 755" "shared"
	assert_eq "$(own_mode "$app/shared/db-backups")" "$du 700" "db-backups"
	assert_no_file "$app/repo.git"
	assert_eq "$(own_mode "$key")" "$du 600" "key"
	assert_eq "$(stat -c %a "$key.pub")" 644 "key.pub"
	assert_grep "$OUT" '^ssh-ed25519 [A-Za-z0-9+/=]+ vm-autodeploy-p$'
	assert_grep "$OUT" 'read-only deploy key'
	assert_eq "$(stat -c %a "$conf")" 640 "conf mode"
	assert_grep "$STUB_LOG" '^chown -h root:deploy-p '
	assert_grep "$conf" "^APP_ROOT=$app\$"
	diff <(grep -v '^APP_ROOT=' "$conf") <(grep -v '^APP_ROOT=' "$CASE_DIR/src/examples/single-build.conf") >/dev/null ||
		fail "conf differs from the example beyond APP_ROOT"
	assert_grep "$OUT" 'deploy-p ALL=\(root\) NOPASSWD: /usr/bin/systemctl restart '
	assert_grep "$OUT" 'visudo -f /etc/sudoers\.d/vm-autodeploy-p'
	assert_grep "$OUT" "ln -s $app/current /srv/apps/p"
	assert_grep "$OUT" 'sudo -u deploy-p /opt/vm-autodeploy/deploy.sh p --deploy'
	assert_grep "$OUT" 'systemctl enable --now vm-autodeploy@p\.timer'
	assert_eq "$(calls '^chown ')" "$(calls '^chown -h ')" "every chown is chown -h"
	assert_eq "$(calls '^chown ')" 7 "chowns: releases state home db-backups key conf app"
	assert_eq "$(stat -c %a "$dropin")" 644 "drop-in mode"
	assert_eq "$(stat -c %a "${dropin%/*}")" 755 "drop-in dir mode"
	assert_eq "$(<"$dropin")" "$(printf '[Unit]\nRequiresMountsFor=%s' "$app")" "drop-in content"
	assert_grep "$STUB_LOG" '^systemctl daemon-reload$'
	sums=$(cksum "$key" "$key.pub" "$conf" "$dropin")
	: >"$STUB_LOG"
	run_install project p --app-root "$app"
	assert_rc 0
	assert_eq "$(calls '^useradd')" 0
	assert_eq "$(grep '^chown' "$STUB_LOG")" "chown -h deploy-p:deploy-p -- $app" "rerun chowns only the app root"
	assert_eq "$(cksum "$key" "$key.pub" "$conf" "$dropin")" "$sums" "rerun changed key, conf or drop-in"
	assert_eq "$(find "$r" -name ".*" | wc -l)" 0 "leftover temp files"
	rmdir "$app/state"
	: >"$STUB_LOG"
	run_install project p --app-root "$app"
	assert_rc 0
	assert_eq "$(own_mode "$app/state")" "$du 750" "recreated state"
	assert_eq "$(calls "^chown -h deploy-p:deploy-p -- $app/state\$")" 1
	chmod 777 "$app/releases"
	run_install project p --app-root "$app"
	assert_rc 1
	assert_grep "$OUT" "chmod 755 $app/releases"
	assert_eq "$(stat -c %a "$app/releases")" 777 "verify must not fix"
	chmod 755 "$app/releases"
	chmod 755 "$app/shared/db-backups"
	run_install project p --app-root "$app"
	assert_rc 1
	assert_grep "$OUT" "chown -h deploy-p:deploy-p $app/shared/db-backups && chmod 700 $app/shared/db-backups"
	assert_eq "$(stat -c %a "$app/shared/db-backups")" 755 "verify must not fix db-backups"
	rmdir "$app/shared/db-backups"
	run_install project p --app-root "$app"
	assert_rc 1
	assert_grep "$OUT" "install -d -o deploy-p -g deploy-p -m 700 $app/shared/db-backups"
	assert_no_file "$app/shared/db-backups"
	ln -s /tmp "$app/shared/db-backups"
	run_install project p --app-root "$app"
	assert_rc 1
	assert_grep "$OUT" "$app/shared/db-backups is not a real dir"
	rm "$app/shared/db-backups"
	run_install project p --app-root "$CASE_DIR/srv/other"
	assert_rc 1
	assert_grep "$OUT" 'app root mismatch'
	assert_no_file "$CASE_DIR/srv/other"
}

t_install_interrupted() {
	make_install
	local app="$CASE_DIR/srv/p" du=$((TEST_UID + 2))
	run env DIE_AT=chown:state "$BASH" "$CASE_DIR/src/install.sh" project p --app-root "$app"
	assert_rc 137
	assert_eq "$(own_mode "$app")" "$TEST_UID 755" "app root still root-owned"
	assert_eq "$(own_mode "$app/state")" "$TEST_UID 750" "state still root-owned"
	mkdir -p "$app/shared/db-backups" && chmod 755 "$app/shared/db-backups"
	: >"$STUB_LOG"
	run_install project p --app-root "$app"
	assert_rc 0
	assert_eq "$(own_mode "$app/shared/db-backups")" "$du 700" "db-backups repaired while root-owned"
	assert_eq "$(own_mode "$app/shared")" "$TEST_UID 755" "shared"
	assert_eq "$(calls "^chown -h deploy-p:deploy-p -- $app/state\$")" 1 "state re-applied"
	assert_eq "$(own_mode "$app/state")" "$du 750"
	assert_eq "$(own_mode "$app")" "$du 755"
	: >"$STUB_LOG"
	run_install project p --app-root "$app"
	assert_rc 0
	assert_eq "$(grep '^chown' "$STUB_LOG")" "chown -h deploy-p:deploy-p -- $app" "verify branch chowns only the app root"
	mkdir -m 777 "$CASE_DIR/srv/q"
	run env DIE_AT=check:subdirs "$BASH" "$CASE_DIR/src/install.sh" project q --app-root "$CASE_DIR/srv/q"
	assert_rc 137
	assert_eq "$(stat -c %a "$CASE_DIR/srv/q")" 755 "app root secured before the subdir checks"
}

t_install_trust() {
	make_install
	local srv="$CASE_DIR/srv" passwd="$STUB_STATE/passwd"
	mkdir -m 775 "$srv/gw"
	assert_install_refused 'writable' project p --app-root "$srv/gw/sub/p"
	chmod 755 "$srv/gw"
	mkdir "$srv/real"
	ln -s real "$srv/link"
	assert_install_refused 'symlink' project p --app-root "$srv/link/p"
	mkdir -p "$srv/p3"
	ln -s "$srv/real" "$srv/p3/releases"
	assert_install_refused 'releases' project p --app-root "$srv/p3"
	printf 'deploy-p:x:%d:%d::/elsewhere/home:/usr/sbin/nologin\n' $((TEST_UID + 2)) $((TEST_UID + 2)) >"$passwd"
	assert_install_refused 'app root mismatch' project p --app-root "$srv/p4"
	printf 'svc-p:x:0:0::/nonexistent:/usr/sbin/nologin\n' >"$passwd"
	assert_install_refused 'uid 0' project p --app-root "$srv/p5"
	printf 'deploy-p:x:%d:%d::%s:/usr/sbin/nologin\nsvc-p:x:%d:%d::/nonexistent:/usr/sbin/nologin\n' \
		$((TEST_UID + 5)) $((TEST_UID + 5)) "$srv/p6/home" $((TEST_UID + 5)) $((TEST_UID + 5)) >"$passwd"
	assert_install_refused 'same uid' project p --app-root "$srv/p6"
	rm "$passwd"
	mkdir -m 775 "$CASE_DIR/root/etc"
	run_install tool
	assert_rc 1
	assert_grep "$OUT" 'writable'
	assert_no_file "$CASE_DIR/root/etc/vm-autodeploy"
}

t_install_node() {
	make_install
	local r="$CASE_DIR/root" ver=v99.1.2 arch name sum pins
	case "$(uname -m)" in
	x86_64) arch=x64 ;;
	aarch64) arch=arm64 ;;
	*) fail "unsupported test arch $(uname -m)" ;;
	esac
	name="node-$ver-linux-$arch"
	pins="$r/opt/vm-autodeploy/node-versions.sha256"
	mkdir -p "$CASE_DIR/tarball/$name/bin"
	printf '#!/bin/sh\necho %s\n' "$ver" >"$CASE_DIR/tarball/$name/bin/node"
	chmod 755 "$CASE_DIR/tarball/$name/bin/node"
	tar -czf "$STUB_STATE/download" -C "$CASE_DIR/tarball" "$name"
	sum=$(sha256sum <"$STUB_STATE/download")
	sum=${sum%% *}
	run_install node "$ver"
	assert_rc 1
	assert_grep "$OUT" 'install\.sh tool'
	run_install tool
	assert_rc 0
	: >"$STUB_LOG"
	run_install node "$ver"
	assert_rc 1
	assert_grep "$OUT" 'not pinned'
	printf '%064d  %s.tar.gz\n' 0 "$name" >>"$CASE_DIR/src/node-versions.sha256"
	printf '%s  %s.tar.gz\n' "$sum" "$name" >>"$pins"
	echo 22 >"$STUB_STATE/download.seq"
	run_install node "$ver"
	assert_rc 1
	cp "$STUB_STATE/download" "$CASE_DIR/download.good"
	echo junk >"$STUB_STATE/download"
	run_install node "$ver"
	assert_rc 1
	assert_grep "$OUT" 'checksum'
	assert_eq "$(find "$r/opt/node" -mindepth 1 | wc -l)" 0 "nothing installed after failures"
	cp "$CASE_DIR/download.good" "$STUB_STATE/download"
	mkdir -p "$r/opt/node/.$ver.tmp"
	echo junk >"$r/opt/node/.$ver.tmp/junk"
	: >"$STUB_LOG"
	run_install node "$ver"
	assert_rc 0
	assert_grep "$STUB_LOG" "^curl -q -fsS --proto =https --tlsv1.2 -o .* https://nodejs\.org/dist/$ver/$name\.tar\.gz\$"
	assert_eq "$("$r/opt/node/$ver/bin/node")" "$ver"
	assert_eq "$(stat -c %a "$r/opt/node/$ver")" 755
	assert_no_file "$r/opt/node/.$ver.tmp"
	assert_eq "$(find "$CASE_DIR/tmpdir" -mindepth 1 | wc -l)" 0 "download temp dir left"
	: >"$STUB_LOG"
	run_install node "$ver"
	assert_rc 0
	assert_grep "$OUT" 'already installed'
	assert_eq "$(calls '^curl')" 0
}

t_examples_valid() {
	make_deploy
	local f n=0
	: >"$ETC/test-db.cnf"
	for f in "$ROOT_DIR"/examples/*.conf; do
		sed -e 's|<org>|org|g' -e "s|^APP_ROOT=.*|APP_ROOT=$APP_ROOT|" -e "s|^NODE_BIN=.*|NODE_BIN=$CASE_DIR/node/bin|" \
			-e "s|^source /opt/vm-autodeploy/hooks/|source $ROOT_DIR/hooks/|" -e "s|^DB_CNF=.*|DB_CNF=$ETC/test-db.cnf|" \
			"$f" >"$ETC/test.conf"
		chmod 640 "$ETC/test.conf"
		run_deploy test --status
		if grep -q 'conf error' "$OUT"; then fail "${f##*/} refused: $(<"$OUT")"; fi
		[[ "$RC" == 0 ]] || fail "${f##*/}: rc $RC: $(<"$OUT")"
		n=$((n + 1))
	done
	assert_eq "$n" 3 "example confs"
	assert_grep "$ROOT_DIR/examples/api-two-instances.conf" '^source /opt/vm-autodeploy/hooks/mysql-dump-import\.sh$'
}

# An unedited example (install.sh's stub conf) must fail on REPO's placeholder, not run `<org>` as a redirect.
t_examples_placeholder_refused() {
	make_deploy
	local f
	: >"$ETC/test-db.cnf"
	for f in "$ROOT_DIR"/examples/*.conf; do
		sed -e "s|^APP_ROOT=.*|APP_ROOT=$APP_ROOT|" -e "s|^NODE_BIN=.*|NODE_BIN=$CASE_DIR/node/bin|" \
			-e "s|^source /opt/vm-autodeploy/hooks/|source $ROOT_DIR/hooks/|" -e "s|^DB_CNF=.*|DB_CNF=$ETC/test-db.cnf|" \
			"$f" >"$ETC/test.conf"
		chmod 640 "$ETC/test.conf"
		run_deploy test --status
		assert_rc 1
		assert_grep "$OUT" 'conf error: REPO must be'
		assert_no_grep "$OUT" 'org: |No such file|Permission denied'
	done
}

t_units_static() {
	local svc="$ROOT_DIR/systemd/vm-autodeploy@.service" timer="$ROOT_DIR/systemd/vm-autodeploy@.timer" line u
	local budget minutes
	for line in 'Type=oneshot' 'User=deploy-%i' 'Group=deploy-%i' 'ExecStart=/opt/vm-autodeploy/deploy\.sh %i --tick' \
		'KillMode=control-group' 'Wants=network-online\.target' 'After=network-online\.target'; do
		assert_grep "$svc" "^$line\$"
	done
	assert_no_grep "$svc" '^NoNewPrivileges'
	budget=$(sed -n 's/^MAX_BUDGET=\([0-9]*\).*/\1/p' "$ROOT_DIR/deploy.sh")
	minutes=$(sed -n 's/^TimeoutStartSec=\([0-9]*\)min$/\1/p' "$svc")
	[[ -n "$budget" && -n "$minutes" ]] || fail "MAX_BUDGET or TimeoutStartSec not found"
	assert_eq "$((minutes * 60))" "$budget" "TimeoutStartSec vs MAX_BUDGET"
	for line in 'OnCalendar=minutely' 'Persistent=false' 'WantedBy=timers\.target'; do assert_grep "$timer" "^$line\$"; done
	for u in my-api@.service my-service.service my-backend.service; do
		for line in 'User=svc-' 'Group=svc-' 'Restart=on-failure$' 'WorkingDirectory=/srv/apps/' \
			'ExecStart=/opt/node/v[0-9.]+/bin/node ' 'WantedBy=multi-user\.target$'; do
			assert_grep "$ROOT_DIR/systemd/examples/$u" "^$line"
		done
	done
	assert_grep "$ROOT_DIR/systemd/examples/my-api@.service" '^EnvironmentFile=/etc/my-api/%i\.env$'
	assert_grep "$ROOT_DIR/systemd/examples/my-service.service" '^WorkingDirectory=/srv/apps/my-service/dist$'
	assert_grep "$ROOT_DIR/systemd/examples/my-backend.service" '^WorkingDirectory=/srv/apps/my-backend/packages/backend$'
}

t_pinned_data() {
	local hosts="$ROOT_DIR/known_hosts" pins="$ROOT_DIR/node-versions.sha256" fp line ver arch major
	local pin_re='^[0-9a-f]{64}  node-v[0-9]+\.[0-9]+\.[0-9]+-linux-(x64|arm64)\.tar\.gz$'
	run ssh-keygen -lf "$hosts"
	assert_rc 0
	assert_eq "$(wc -l <"$OUT")" 6 "known_hosts keys"
	for fp in SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU SHA256:p2QAMXNIC1TJYWeIOttrVc98/R1BUFWu3/LiyKgUfQM \
		SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s; do
		assert_eq "$(grep -cF " $fp " "$OUT")" 2 "$fp"
	done
	assert_eq "$(grep -c '^github\.com ' "$hosts")" 3 "github.com lines"
	assert_eq "$(grep -c '^\[ssh\.github\.com\]:443 ' "$hosts")" 3 "ssh.github.com:443 lines"
	while IFS= read -r line; do
		[[ "$line" =~ $pin_re ]] || fail "bad pin line: $line"
	done <"$pins"
	for major in 22 24 26; do
		for arch in x64 arm64; do
			assert_eq "$(grep -cE "  node-v$major\.[0-9]+\.[0-9]+-linux-$arch\.tar\.gz\$" "$pins")" 1 "v$major $arch pin"
		done
	done
	while read -r ver; do
		for arch in x64 arm64; do assert_grep "$pins" "  node-$ver-linux-$arch\.tar\.gz\$"; done
	done < <(grep -ohE '/opt/node/v[0-9]+\.[0-9]+\.[0-9]+' "$ROOT_DIR"/examples/*.conf "$ROOT_DIR"/systemd/examples/* |
		sed 's|/opt/node/||' | sort -u)
}

# ---------- phase j: README operator guide ----------

# Print every backtick span in column 2 of the table rows under README heading <heading>, one per line.
readme_messages() {
	awk -v h="$1" '/^## / { in_sec = ($0 == h) } in_sec && /^\|/' "$ROOT_DIR/README.md" |
		while IFS='|' read -r _ _ col _; do grep -o '`[^`]*`' <<<"$col" | tr -d '`' || true; done
}

# Print an ERE for message template <t>: literal text escaped, each <placeholder> as .*
template_re() {
	local t=$1 re=''
	while [[ "$t" =~ ^([^\<]*)\<[^\>]*\>(.*)$ ]]; do
		re+="$(sed 's/[][\.*^$()+?{}|/]/\\&/g' <<<"${BASH_REMATCH[1]}").*"
		t=${BASH_REMATCH[2]}
	done
	re+=$(sed 's/[][\.*^$()+?{}|/]/\\&/g' <<<"$t")
	printf '%s\n' "$re"
}

t_readme_consistency() {
	local readme="$ROOT_DIR/README.md" usage mode modes=() entry section min msg n
	usage=$(sed -n 's/.*"usage: deploy\.sh <project> \[\(.*\)\]"$/\1/p' "$ROOT_DIR/deploy.sh")
	[[ -n "$usage" ]] || fail "deploy.sh usage line not found"
	mapfile -t modes < <(grep -oE -- '--[a-z-]+' <<<"$usage")
	assert_eq "${#modes[@]}" 11 "usage modes"
	while read -r mode; do
		printf '%s\n' "${modes[@]}" | grep -qx -- "$mode" || fail "README uses unknown mode $mode"
	done < <(grep -oE 'deploy\.sh [a-z<>-]+ --[a-z-]+' "$readme" | grep -oE -- '--[a-z-]+$')
	for mode in "${modes[@]}"; do
		grep -qE -- "deploy\.sh [a-z<>-]+ $mode([^a-z-]|\$)" "$readme" || fail "mode $mode is not documented in README"
	done
	for mode in list status deploy redeploy force rollback hold resume import-db db-baseline logs; do
		grep -qE -- "vm-autodeploy $mode( |\`|\$)" "$readme" || fail "CLI command $mode is not documented in README"
		grep -qE -- "^  $mode( |\$)" <("$BASH" "$ROOT_DIR/vm-autodeploy" help) || fail "CLI help lacks $mode"
	done
	for entry in "## Logs and alerts:10" "## When a project is held:12"; do
		section=${entry%:*} min=${entry##*:} n=0
		while IFS= read -r msg; do
			grep -qE -- "$(template_re "$msg")" "$ROOT_DIR/deploy.sh" || fail "README message not in deploy.sh: $msg"
			n=$((n + 1))
		done < <(readme_messages "$section")
		((n >= min)) || fail "$section: $n messages, expected at least $min"
	done
	assert_eq "$(template_re 'deployed <id> (<sha12>)')" 'deployed .* \(.*\)' "template_re"
}

# ---------- phase k: help, --redeploy, last_result, --summary ----------

# Print field <n> of state/last_result (1 epoch, 2 result, 3 ref).
result_field() { cut -d' ' -f"$1" <<<"$(state last_result)"; }

# Assert state/last_result is "<epoch> <result> <ref>" with a recent epoch.
assert_result() {
	local epoch
	epoch=$(result_field 1)
	if ! [[ "$epoch" =~ ^[0-9]+$ ]] || (($(date +%s) - epoch >= 600)); then fail "last_result epoch [$epoch] not recent"; fi
	assert_eq "$(result_field 2) $(result_field 3)" "$1 $2" "last_result"
}

# Print deploy.sh's SUMMARY_RE (a literal single-quoted line).
summary_re() { sed -n "s/^SUMMARY_RE='\(.*\)'\$/\1/p" "$ROOT_DIR/deploy.sh"; }

# Run --summary and assert the output is exactly one line matching SUMMARY_RE and equal to <expected> (an ERE).
assert_summary() {
	local re
	re=$(summary_re)
	[[ -n "$re" ]] || fail "SUMMARY_RE not found in deploy.sh"
	run_deploy test --summary
	assert_rc 0
	assert_eq "$(wc -l <"$OUT")" 1 "summary lines"
	[[ "$(tail -c 1 "$OUT")" == "" ]] || fail "summary lacks a final newline"
	grep -qE -- "$re" "$OUT" || fail "summary does not match SUMMARY_RE: $(<"$OUT")"
	grep -qE -- "^$1\$" "$OUT" || fail "summary [$(<"$OUT")] is not /$1/"
}

t_help_no_args() {
	make_deploy
	run_deploy
	assert_rc 64
	"$BASH" "$CASE_DIR/deploy.sh" >"$CASE_DIR/help.out" 2>/dev/null || true
	assert_grep "$CASE_DIR/help.out" '^usage: deploy\.sh <project>'
	assert_grep "$CASE_DIR/help.out" '^ +--redeploy '
	assert_grep "$CASE_DIR/help.out" '^ +--summary '
	assert_grep "$CASE_DIR/help.out" 'vm-autodeploy'
}

t_help_flag() {
	make_deploy
	local flag
	for flag in -h --help; do
		run_deploy "$flag"
		assert_rc 0
		assert_grep "$OUT" '^ +--redeploy '
	done
	assert_not_sourced
}

t_redeploy_unchanged_restarts() {
	write_conf
	make_deploy
	local a
	a=$(deploy_ok)
	: >"$STUB_LOG"
	run_deploy test --redeploy
	assert_rc 0
	assert_grep "$OUT" '^decide: restart \(up to date at [0-9a-f]{12}\)$'
	assert_no_grep "$OUT" '^built '
	assert_eq "$(release_dirs)" "$a"
	assert_eq "$(restarts)" "app@1.service app@2.service"
	assert_eq "$(running app@1.service) $(running app@2.service)" "$a $a"
	assert_eq "$(state unit.app@1.service) $(state unit.app@2.service)" "$a $a"
	assert_eq "$(state deployed)" "$a"
	assert_no_file "$APP_ROOT/state/HOLD"
	assert_result restarted "$a"
	assert_grep "$STUB_STATE/journal.log" "\[INFO\] .* test: restarted $a"
}

t_redeploy_new_commit_deploys() {
	write_conf
	make_deploy
	local a b tip
	a=$(deploy_ok)
	tip=$(origin_commit app.js v2)
	run_deploy test --redeploy
	assert_rc 0
	assert_grep "$OUT" "^decide: deploy ${tip:0:12} \(new commit\)$"
	b=$(state deployed)
	[[ "$b" != "$a" && "$b" == "${tip:0:12}"-* ]] || fail "new commit not deployed: $b"
	assert_result deployed "$b"
}

t_redeploy_rejected_tip_restarts() {
	write_conf
	make_deploy
	local a bad
	a=$(deploy_ok)
	bad=$(origin_commit health.app@2.service 500)
	run_deploy test --deploy
	assert_rc 1
	assert_eq "$(state rejected)" "$bad"
	: >"$STUB_LOG"
	run_deploy test --redeploy
	assert_rc 0
	assert_grep "$OUT" "^decide: restart \(${bad:0:12} was rejected\)$"
	assert_eq "$(restarts)" "app@1.service app@2.service"
	assert_eq "$(state deployed)" "$a"
	assert_eq "$(release_dirs | wc -l)" 2
	assert_result restarted "$a"
}

t_redeploy_watch_paths_restarts() {
	write_conf WATCH_PATHS=src
	make_deploy
	local a
	origin_commit src/a.js 1 >/dev/null
	a=$(deploy_ok)
	origin_commit docs/x.md 1 >/dev/null
	: >"$STUB_LOG"
	run_deploy test --redeploy
	assert_rc 0
	assert_grep "$OUT" '^decide: restart \(no changes under WATCH_PATHS since [0-9a-f]{12}\)$'
	assert_eq "$(restarts)" "app@1.service app@2.service"
	assert_eq "$(state deployed)" "$a"
}

t_redeploy_restart_fail() {
	write_conf
	make_deploy
	local a b
	a=$(deploy_ok)
	: >"$STUB_LOG"
	echo 1 >"$STUB_STATE/systemctl.seq"
	run_deploy test --redeploy
	assert_rc 1
	assert_grep "$OUT" 'restart of app@1\.service failed'
	assert_eq "$(restarts)" app@1.service
	assert_no_file "$APP_ROOT/state/HOLD"
	assert_eq "$(state deployed)" "$a"
	assert_eq "$(state unit.app@1.service)" "$a"
	assert_grep "$APP_ROOT/state/journal" ' phase=done '
	assert_result restart-failed "$a"
	assert_grep "$STUB_STATE/journal.log" "\[CRIT\] .* test: restart of $a failed"
	origin_commit app.js v2 >/dev/null
	b=$(deploy_ok)
	[[ "$b" != "$a" ]] || fail "new commit not deployed after a failed restart"
	assert_result deployed "$b"
}

t_redeploy_health_fail() {
	write_conf
	make_deploy
	local a
	a=$(deploy_ok)
	: >"$STUB_LOG"
	echo 500 >"$STUB_STATE/curl_force"
	run_deploy test --redeploy
	assert_rc 1
	assert_grep "$OUT" 'health check of app@1\.service failed'
	assert_eq "$(restarts)" app@1.service
	assert_no_file "$APP_ROOT/state/HOLD"
	assert_eq "$(state deployed)" "$a"
	assert_result restart-failed "$a"
}

t_redeploy_killed_mid_restart() {
	write_conf
	make_deploy
	local a
	a=$(deploy_ok)
	run env DIE_AT=restarted:app@1.service "$BASH" "$CASE_DIR/deploy.sh" test --redeploy
	assert_rc 137
	assert_eq "$(state unit.app@1.service) $(state unit.app@2.service)" "$a $a"
	assert_grep "$APP_ROOT/state/journal" ' phase=done '
	: >"$STUB_LOG"
	run_deploy test --redeploy
	assert_rc 0
	assert_no_grep "$OUT" 'recovering'
	assert_eq "$(restarts)" "app@1.service app@2.service"
	run_deploy test --resume
	assert_grep "$OUT" 'not held'
}

t_redeploy_unresolved_pin_refused() {
	write_conf
	make_deploy
	local a
	a=$(deploy_ok)
	echo "$a 0123456789ab-20260101T000000-abcd" >"$APP_ROOT/state/unit.app@2.service"
	: >"$STUB_LOG"
	run_deploy test --redeploy
	assert_rc 1
	assert_grep "$OUT" '^redeploy refused: state/unit\.app@2\.service is not resolved'
	assert_eq "$(restarts || true)" ""
	echo "$a" >"$APP_ROOT/state/unit.app@2.service"
	mkdir -p "$APP_ROOT/releases/0123456789ab-20260101T000000-abcd"
	ln -sfn "$APP_ROOT/releases/0123456789ab-20260101T000000-abcd" "$APP_ROOT/current"
	run_deploy test --redeploy
	assert_rc 1
	assert_grep "$OUT" '^redeploy refused: current is .* but deployed is '
	assert_eq "$(restarts || true)" ""
	reset_app
	mkdir -p "$APP_ROOT/state"
	origin_tip >"$APP_ROOT/state/rejected"
	run_deploy test --redeploy
	assert_rc 1
	assert_grep "$OUT" 'nothing deployed yet'
	assert_eq "$(restarts || true)" ""
}

t_redeploy_held() {
	write_conf
	make_deploy
	deploy_ok >/dev/null
	run_deploy test --hold maintenance
	: >"$STUB_LOG"
	run_deploy test --redeploy
	assert_rc 0
	assert_grep "$OUT" 'held:'
	assert_eq "$(restarts || true)" ""
}

t_redeploy_busy() {
	write_conf
	make_deploy
	hold_lock
	run_deploy test --redeploy
	assert_rc 75
	release_lock
}

t_last_result_outcomes() {
	write_conf
	make_deploy
	local a tip
	a=$(deploy_ok)
	assert_result deployed "$a"
	write_conf 'build() { exit 3; }'
	tip=$(origin_commit app.js v2)
	run_deploy test --deploy
	assert_rc 1
	assert_result build-failed "${tip:0:12}"
	write_conf
	tip=$(origin_commit .gitmodules x)
	run_deploy test --deploy
	assert_rc 1
	assert_result refused "${tip:0:12}"
	git -C "$ORIGIN" rm -q .gitmodules
	printf '500\n' >"$ORIGIN/health.app@2.service"
	tip=$(origin_commit_all bad)
	run_deploy test --deploy
	assert_rc 1
	assert_eq "$(result_field 2)" rolled-back
	[[ "$(result_field 3)" == "${tip:0:12}"-* ]] || fail "rolled-back ref $(result_field 3) is not the new release"
	run_deploy test --rollback "$a"
	assert_rc 0
	assert_result manual-rollback "$a"
	reset_app
	echo 500 >"$STUB_STATE/curl_force"
	run_deploy test --deploy
	assert_rc 1
	assert_eq "$(result_field 2)" held
	assert_eq "$(result_field 3)" "$(the_release)"
}

t_last_result_interrupted_build() {
	write_conf
	make_deploy
	local interrupted
	run env DIE_AT=build:extracted "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 137
	interrupted=$(journal_new)
	run_deploy test --hold check
	assert_grep "$OUT" "recovering interrupted build $interrupted"
	assert_result build-failed "$interrupted"
	run_deploy test --resume
	assert_rc 0
	assert_result deployed "$(deploy_ok)"
}

t_last_result_write_fail_nonfatal() {
	write_conf
	make_deploy
	run env FAIL_AT=write:last_result "$BASH" "$CASE_DIR/deploy.sh" test --deploy
	assert_rc 0
	assert_grep "$OUT" 'WARN could not record last_result'
	assert_file "$APP_ROOT/state/deployed"
	assert_grep "$APP_ROOT/state/journal" ' phase=done '
}

t_status_last_result() {
	write_conf
	make_deploy
	local a
	a=$(deploy_ok)
	run_deploy test --status
	assert_rc 0
	assert_grep "$OUT" '^enabled: yes$'
	assert_grep "$OUT" "^last_result: [0-9]+ deployed $a \([0-9]+s ago\)$"
	echo garbage >"$APP_ROOT/state/last_result"
	run_deploy test --status
	assert_grep "$OUT" '^last_result: invalid$'
	echo "99999999999 deployed $a" >"$APP_ROOT/state/last_result"
	run_deploy test --status
	assert_grep "$OUT" "^last_result: 99999999999 deployed $a \(in the future\)$"
	write_conf ENABLED=no
	run_deploy test --status
	assert_grep "$OUT" '^enabled: no$'
}

t_summary_grammar() {
	local a f id='[0-9a-f]{12}-[0-9]{8}T[0-9]{6}-[0-9a-f]{4}'
	write_conf ENABLED=no
	make_deploy
	assert_summary 'summary v1 enabled=no held=no live=- result=- result_at=- result_ref=- last_poll=-'
	assert_no_file "$APP_ROOT/state"
	write_conf
	a=$(deploy_ok)
	assert_summary "summary v1 enabled=yes held=no live=$a result=deployed result_at=[0-9]+ result_ref=$a last_poll=[0-9]+"
	run_deploy test --hold x
	assert_summary "summary v1 enabled=yes held=yes live=$id result=deployed result_at=[0-9]+ result_ref=$id last_poll=[0-9]+"
	for f in deployed last_result last_poll; do echo garbage >"$APP_ROOT/state/$f"; done
	assert_summary 'summary v1 enabled=yes held=yes live=invalid result=invalid result_at=- result_ref=- last_poll=invalid'
	rm "$APP_ROOT/state/last_result"
	chmod 000 "$APP_ROOT/state/deployed" "$APP_ROOT/state/last_poll"
	assert_summary 'summary v1 enabled=yes held=yes live=unreadable result=- result_at=- result_ref=- last_poll=unreadable'
	chmod 644 "$APP_ROOT/state/deployed" "$APP_ROOT/state/last_poll"
	echo "1 restart-failed ${a:0:12}" >"$APP_ROOT/state/last_result"
	assert_summary "summary v1 enabled=yes held=yes live=invalid result=restart-failed result_at=1 result_ref=${a:0:12} last_poll=invalid"
}

# ---------- phase l: vm-autodeploy operator CLI ----------

# Copy vm-autodeploy (and deploy.sh, via make_deploy) into the case dir with seams patched: fixture conf dir, the
# patched deploy.sh, the test user as root, the stub PATH. Seeds deploy-<p> passwd lines (distinct uids) for <p>...
make_cli() {
	local dst="$CASE_DIR/vm-autodeploy" p uid=$((TEST_UID + 10))
	make_deploy
	chmod 755 "$CASE_DIR/deploy.sh"
	sed -e "s|^ETC_DIR=/etc/vm-autodeploy\$|ETC_DIR=$ETC|" \
		-e "s|^DEPLOY_SH=/opt/vm-autodeploy/deploy.sh\$|DEPLOY_SH=$CASE_DIR/deploy.sh|" \
		-e "s|^ROOT_UID=0\$|ROOT_UID=$TEST_UID|" \
		-e "s|^SAFE_PATH=/usr/local/sbin:.*\$|SAFE_PATH=$PATH|" \
		"$ROOT_DIR/vm-autodeploy" >"$dst"
	grep -qx "ETC_DIR=$ETC" "$dst" || fail "make_cli: ETC_DIR seam not patched"
	grep -qx "DEPLOY_SH=$CASE_DIR/deploy.sh" "$dst" || fail "make_cli: DEPLOY_SH seam not patched"
	grep -qx "ROOT_UID=$TEST_UID" "$dst" || fail "make_cli: ROOT_UID seam not patched"
	grep -qx "SAFE_PATH=$PATH" "$dst" || fail "make_cli: SAFE_PATH seam not patched"
	for p in "$@"; do
		printf 'deploy-%s:x:%d:%d::/nonexistent:/usr/sbin/nologin\n' "$p" "$uid" "$uid" >>"$STUB_STATE/passwd"
		uid=$((uid + 1))
	done
}

# Run the patched vm-autodeploy with the given args.
run_cli() { run "$BASH" "$CASE_DIR/vm-autodeploy" "$@"; }

# Write $ETC/two.conf: the base conf (from test.conf) for a second project with its own app root, plus extra lines.
write_conf_two() {
	mkdir -p "$CASE_DIR/app2/shared"
	sed -e "s|^APP_ROOT=.*|APP_ROOT=$CASE_DIR/app2|" -e '/^: >/d' "$ETC/test.conf" >"$ETC/two.conf"
	printf '%s\n' "$@" >>"$ETC/two.conf"
	chmod 640 "$ETC/two.conf"
}

# Point the CLI copy's DEPLOY_SH at a fake that prints $CASE_DIR/payload and exits with $CASE_DIR/payload.rc.
fake_summary() {
	printf '#!/usr/bin/env bash\ncat %q\nexit "$(cat %q)"\n' "$CASE_DIR/payload" "$CASE_DIR/payload.rc" >"$CASE_DIR/fake.sh"
	chmod 755 "$CASE_DIR/fake.sh"
	sed -i "s|^DEPLOY_SH=.*|DEPLOY_SH=$CASE_DIR/fake.sh|" "$CASE_DIR/vm-autodeploy"
}

# Take hold_lock again in the same case (its FIFO and marker are left behind by the previous one).
rehold_lock() {
	rm -f "$CASE_DIR/release" "$CASE_DIR/locked"
	hold_lock
}

t_cli_help() {
	make_cli
	run_cli
	assert_rc 64
	"$BASH" "$CASE_DIR/vm-autodeploy" >"$CASE_DIR/help.out" 2>/dev/null || true
	assert_grep "$CASE_DIR/help.out" '^usage: sudo vm-autodeploy'
	assert_grep "$CASE_DIR/help.out" '^  redeploy <project>\|--all '
	assert_grep "$CASE_DIR/help.out" '^  logs <project>'
	local args
	for args in help -h --help; do
		run_cli "$args"
		assert_rc 0
	done
	for args in bogus deploy "deploy a b" "list x" "status" "rollback a b c" "db-baseline a" "logs"; do
		# shellcheck disable=SC2086 # word splitting intended
		run_cli $args
		[[ "$RC" == 64 ]] || fail "args [$args]: expected 64, got $RC"
	done
}

t_cli_requires_root() {
	write_conf
	make_cli test
	sed -i 's/^ROOT_UID=.*/ROOT_UID=4000000/' "$CASE_DIR/vm-autodeploy"
	local args
	for args in list "deploy test" "deploy --all" "status test" "logs test"; do
		# shellcheck disable=SC2086 # word splitting intended
		run_cli $args
		[[ "$RC" == 1 ]] || fail "args [$args]: expected 1, got $RC"
		assert_grep "$OUT" 'run as root'
	done
	assert_no_grep "$STUB_LOG" '^(sudo|journalctl) '
	run_cli help
	assert_rc 0
}

t_cli_bad_project() {
	write_conf
	make_cli test
	local name
	for name in Bad ../x 'a b' 'test;id' --all; do
		run_cli status "$name"
		[[ "$RC" == 64 ]] || fail "name [$name]: expected 64, got $RC"
	done
	run_cli deploy missing
	assert_rc 1
	assert_grep "$OUT" 'no conf'
	assert_no_grep "$STUB_LOG" '^sudo '
}

t_cli_deploy_user_checks() {
	write_conf
	write_conf_two
	make_cli
	run_cli deploy test
	assert_rc 1
	assert_grep "$OUT" 'deploy-test does not exist'
	echo 'deploy-test:x:0:0::/x:/usr/sbin/nologin' >"$STUB_STATE/passwd"
	run_cli deploy test
	assert_rc 1
	assert_grep "$OUT" 'uid 0'
	printf 'deploy-test:x:5000:5000::/x:/bin/false\ndeploy-two:x:5000:5000::/y:/bin/false\n' >"$STUB_STATE/passwd"
	run_cli deploy test
	assert_rc 1
	assert_grep "$OUT" 'shares uid 5000 with deploy-two'
	assert_no_grep "$STUB_LOG" '^sudo '
}

t_cli_deploy_one() {
	write_conf
	make_cli test
	run_cli deploy test
	assert_rc 0
	assert_grep "$OUT" '^decide: deploy '
	assert_grep "$STUB_LOG" "^sudo -n -H -u deploy-test -- $CASE_DIR/deploy.sh test --deploy\$"
	assert_grep "$STUB_STATE/journal.log" '^vm-autodeploy@test: decide: deploy '
	assert_file "$APP_ROOT/state/deployed"
	run_cli redeploy test
	assert_rc 0
	assert_grep "$STUB_STATE/journal.log" '^vm-autodeploy@test: decide: restart '
	run_cli hold test db work
	assert_rc 0
	assert_eq "$(state HOLD)" "db work"
	run_cli status test
	assert_rc 0
	assert_grep "$OUT" '^held: db work$'
	run_cli resume test
	assert_rc 0
	hold_lock
	run_cli deploy test
	assert_rc 75
	release_lock
	write_conf 'build() { exit 3; }'
	origin_commit app.js v2 >/dev/null
	run_cli deploy test
	assert_rc 1
}

t_cli_output_sanitized() {
	write_conf 'build() { printf "A\033[31mB\rC\tD\n"; head -c 10000 /dev/zero | tr "\0" x; echo; }'
	make_cli test
	run_cli deploy test
	assert_rc 0
	assert_grep "$OUT" $'^A\\?\\[31mB\\?C\tD$'
	assert_no_grep "$OUT" $'\033'
	assert_eq "$(awk 'length > 4096' "$OUT" | wc -l)" 0 "lines over 4096 bytes"
	assert_eq "$(grep -E '^x+$' "$OUT" | tr -d '\n' | wc -c)" 10000 "long line content"
	assert_no_grep "$STUB_STATE/journal.log" $'\033'
}

t_cli_logger_fails() {
	write_conf
	make_cli test
	touch "$STUB_STATE/logger_stdin_fail"
	run_cli deploy test
	assert_rc 0
	assert_grep "$OUT" '^decide: deploy '
	assert_grep "$OUT" 'WARN output capture failed \(copy rc [01], logger rc 1\)'
	assert_file "$APP_ROOT/state/deployed"
}

t_cli_terminal_fails() {
	write_conf
	make_cli test
	RC=0
	"$BASH" "$CASE_DIR/vm-autodeploy" deploy test >/dev/full 2>"$OUT" || RC=$?
	assert_rc 0
	assert_grep "$OUT" 'WARN output capture failed \(copy rc 1, logger rc 0\)'
	assert_grep "$STUB_STATE/journal.log" '^vm-autodeploy@test: decide: deploy '
	assert_file "$APP_ROOT/state/deployed"
}

t_cli_deploy_all_aggregates() {
	write_conf
	write_conf_two
	make_cli test two
	run_cli deploy --all
	assert_rc 0
	assert_grep "$OUT" '^== test ==$'
	assert_grep "$OUT" '^== two ==$'
	assert_grep "$OUT" '^test: ok$'
	assert_grep "$OUT" '^two: ok$'
	hold_lock
	run_cli redeploy --all
	assert_rc 75
	assert_grep "$OUT" '^test: busy$'
	assert_grep "$OUT" '^two: ok$'
	release_lock
	write_conf_two 'build() { exit 3; }'
	origin_commit app.js v2 >/dev/null
	rehold_lock
	run_cli deploy --all
	assert_rc 1
	assert_grep "$OUT" '^test: busy$'
	assert_grep "$OUT" '^two: failed \(rc 1\)$'
	release_lock
}

t_cli_no_projects() {
	make_cli
	run_cli list
	assert_rc 0
	assert_grep "$OUT" '^no projects configured$'
	run_cli deploy --all
	assert_rc 0
	assert_grep "$OUT" '^no projects configured$'
	touch "$ETC/Bad_name.conf"
	run_cli list
	assert_rc 0
	assert_grep "$OUT" 'WARN skipping .*Bad_name\.conf'
}

t_cli_list() {
	write_conf
	write_conf_two ENABLED=no
	make_cli test two
	assert_eq "$(sed -n "s/^SUMMARY_RE='\(.*\)'\$/\1/p" "$ROOT_DIR/vm-autodeploy")" "$(summary_re)" "SUMMARY_RE copies"
	echo active >"$STUB_STATE/active.vm-autodeploy@test.timer"
	run_cli list
	assert_rc 0
	assert_grep "$OUT" '^PROJECT +TIMER +ENABLED +HELD +LIVE +LAST-RESULT +WHEN$'
	assert_grep "$OUT" '^test +active +yes +no +- +- +-$'
	assert_grep "$OUT" '^two +\? +no +no +- +- +-$'
	run_cli deploy test
	run_cli list
	assert_rc 0
	assert_grep "$OUT" "^test +active +yes +no +$(state deployed) +deployed +[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}Z\$"
	local valid='summary v1 enabled=yes held=no live=- result=- result_at=- result_ref=- last_poll=-' n
	fake_summary
	echo 0 >"$CASE_DIR/payload.rc"
	for n in 1 2 3 4 5; do
		case "$n" in
		1) printf '%s\033[31mEVIL\n' "$valid" ;;
		2) printf '%s held=yes EVIL\n' "$valid" ;;
		3) printf '%s\n\n' "$valid" ;;
		4) printf '%s' "$valid" ;;
		5) printf '%sEVIL\0\n' "$valid" ;;
		esac >"$CASE_DIR/payload"
		run_cli list
		assert_rc 1
		assert_grep "$OUT" '^test .*error \(bad summary\)'
		assert_no_grep "$OUT" 'EVIL'
	done
	{
		printf '%s\n' "$valid"
		head -c 2000 /dev/zero | tr '\0' x
	} >"$CASE_DIR/payload"
	run_cli list
	assert_rc 1
	assert_grep "$OUT" '^test .*error \('
	printf '%s\n' "$valid" >"$CASE_DIR/payload"
	echo 1 >"$CASE_DIR/payload.rc"
	run_cli list
	assert_rc 1
	assert_grep "$OUT" '^test .*error \(rc 1\)'
}

t_cli_logs() {
	write_conf
	make_cli test
	local matches='_SYSTEMD_UNIT=vm-autodeploy@test\.service \+ SYSLOG_IDENTIFIER=vm-autodeploy@test'
	run_cli logs test
	assert_rc 0
	assert_grep "$STUB_LOG" "^journalctl -o short-iso -n 200 $matches\$"
	run_cli logs test -f -n 50 --since '2026-12-01 10:00'
	assert_rc 0
	assert_grep "$STUB_LOG" "^journalctl -o short-iso -n 50 -f --since=2026-12-01 10:00 $matches\$"
	local args
	for args in "-o json" "--file x" "--directory /" "_PID=1" "+" "-n" "-n 0" "-n 100001" "-n abc" "-f -f" \
		"-n 5 -n 6" "--since" "--since -x" "--since=today"; do
		: >"$STUB_LOG"
		# shellcheck disable=SC2086 # word splitting intended
		run_cli logs test $args
		[[ "$RC" == 64 ]] || fail "logs [$args]: expected 64, got $RC"
		assert_no_grep "$STUB_LOG" '^journalctl '
	done
}

t_install_cli_link() {
	make_install
	local r="$CASE_DIR/root" link="$CASE_DIR/root/usr/local/bin/vm-autodeploy"
	run_install tool
	assert_rc 0
	assert_eq "$(stat -c %a "$r/opt/vm-autodeploy/vm-autodeploy")" 755
	cmp -s "$r/opt/vm-autodeploy/vm-autodeploy" "$CASE_DIR/src/vm-autodeploy" || fail "CLI not installed"
	assert_eq "$(readlink "$link")" "$r/opt/vm-autodeploy/vm-autodeploy"
	run_install tool
	assert_rc 0
	assert_eq "$(readlink "$link")" "$r/opt/vm-autodeploy/vm-autodeploy"
	rm "$r/opt/vm-autodeploy/vm-autodeploy"
	run_install tool
	assert_rc 0
	assert_file "$r/opt/vm-autodeploy/vm-autodeploy"
	rm "$link"
	ln -s /bin/true "$link"
	assert_install_refused 'symlink to somewhere else' tool
	rm "$link"
	echo x >"$link"
	assert_install_refused 'not our link' tool
	rm "$link"
	mkdir "$link"
	assert_install_refused 'not our link' tool
	rmdir "$link"
	chmod 775 "$r/usr/local"
	assert_install_refused 'writable' tool
	chmod 755 "$r/usr/local"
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
