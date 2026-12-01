#!/usr/bin/env bash
# vm-autodeploy: git-poll auto-deploy for Node.js apps on shared VMs. Spec: docs/PLAN.md.
# Usage: deploy.sh <project> [--tick|--deploy|--force|--rollback [id]|--hold [reason...]|--resume|
#                              --import-db|--db-baseline <sha>|--status]
# Exit: 0 ok, skipped or busy tick; 1 refusal or failure; 64 usage; 75 busy (manual modes).
set -Eeuo pipefail
umask 022

# Fixed on purpose: the test suite patches these three lines in a copy; the installed tool has no override.
ETC_DIR=/etc/vm-autodeploy
TRUSTED_UID=0
test_hook() { :; }

MAX_BUDGET=3600 # seconds; must not exceed TimeoutStartSec in systemd/vm-autodeploy@.service
STALE_LOCK_AFTER=3600
SHA_RE='[0-9a-f]{40}'
ID_RE='[0-9a-f]{12}-[0-9]{8}T[0-9]{6}-[0-9a-f]{4}'
CONF_KEYS=(REPO BRANCH APP_ROOT SERVICES NODE_BIN ENABLED POLL_INTERVAL APP_SUBDIR WATCH_PATHS
	SHARED_PATHS_PRE SHARED_PATHS KEEP_RELEASES HEALTH_TIMEOUT STEP_TIMEOUT ALERT_WEBHOOK_FILE
	DB_DUMP_DIR DB_DUMP_FILES DB_BACKUP_SCHEMAS DB_CNF DB_SED)

# Print a message to stderr.
log() { printf '%s\n' "$*" >&2; }

# Print a message and exit with <code>.
die() {
	local code=$1
	shift
	log "$*"
	exit "$code"
}

# Print usage and exit 64.
usage() {
	die 64 "usage: deploy.sh <project> [--tick|--deploy|--force|--rollback [id]|--hold [reason...]|--resume|--import-db|--db-baseline <sha>|--status]"
}

# Fault-injection point; a no-op in the installed tool (see test_hook).
fault() { test_hook "$1"; }

# ---------- arguments and conf ----------

# Parse argv into PROJECT, MODE and MODE_ARGS; usage error on anything malformed.
parse_args() {
	(($# >= 1)) || usage
	PROJECT=$1
	MODE=${2:---tick}
	MODE_ARGS=("${@:3}")
	case "$MODE" in
	--tick | --deploy | --force | --resume | --import-db | --status) ((${#MODE_ARGS[@]} == 0)) || usage ;;
	--rollback) ((${#MODE_ARGS[@]} <= 1)) || usage ;;
	--db-baseline) ((${#MODE_ARGS[@]} == 1)) || usage ;;
	--hold) ;;
	*) usage ;;
	esac
}

# Refuse unless <path> and every ancestor up to / is a non-symlink owned by root or TRUSTED_UID, without g/o write.
check_trusted_path() {
	local path=$1 owner mode
	while :; do
		[[ ! -L "$path" ]] || die 1 "untrusted conf: $path is a symlink"
		read -r owner mode < <(stat -c '%u %a' -- "$path") || die 1 "untrusted conf: cannot stat $path"
		[[ "$owner" == 0 || "$owner" == "$TRUSTED_UID" ]] || die 1 "untrusted conf: $path has owner uid $owner"
		(((8#$mode & 8#022) == 0)) || die 1 "untrusted conf: $path is group/world-writable"
		[[ "$path" == / ]] && return 0
		path=$(dirname "$path")
	done
}

# Clear every known conf key and hook function (so the caller's env can't fill gaps), then source the conf.
load_conf() {
	unset "${CONF_KEYS[@]}"
	unset -f build post_switch
	# shellcheck source=/dev/null
	source "$CONF"
}

# Exit 1 with a conf error.
conf_error() { die 1 "conf error: $*"; }

# Set <key> to its value or <default>; require a decimal integer 1-999999 (no octal, no overflow).
int_key() {
	local key=$1
	printf -v "$key" '%s' "${!key:-$2}"
	[[ "${!key}" =~ ^[1-9][0-9]{0,5}$ ]] || conf_error "$key must be an integer 1-999999"
}

# Refuse path-list entries that are absolute, contain a .. component or start with ':'; "single" allows one entry.
path_key() {
	local key=$1 single=${2:-} entry entries
	read -ra entries <<<"${!key:-}"
	[[ -z "$single" || ${#entries[@]} -le 1 ]] || conf_error "$key must be a single path"
	for entry in "${entries[@]}"; do
		[[ "$entry" != /* && "$entry" != :* && "/$entry/" != */../* ]] || conf_error "$key: invalid path $entry"
	done
}

# Parse SERVICES ("unit|url[|2xx|any] ...") into the UNITS, URLS and EXPECTS arrays.
parse_services() {
	local entry entries unit url expect pipes
	UNITS=() URLS=() EXPECTS=()
	read -ra entries <<<"$SERVICES"
	for entry in "${entries[@]}"; do
		pipes=${entry//[^|]/}
		((${#pipes} >= 1 && ${#pipes} <= 2)) || conf_error "SERVICES: want unit|url[|expect]: $entry"
		IFS='|' read -r unit url expect <<<"$entry"
		[[ "$unit" =~ ^[A-Za-z0-9@._-]+$ ]] || conf_error "SERVICES: invalid unit name: $unit"
		[[ "$url" =~ ^https?://[^/@[:space:]]+(/[^[:space:]]*)?$ ]] ||
			conf_error "SERVICES: health URL must be http(s) without credentials: $unit"
		expect=${expect:-2xx}
		[[ "$expect" == 2xx || "$expect" == any ]] || conf_error "SERVICES: expect must be 2xx or any: $unit"
		UNITS+=("$unit") URLS+=("$url") EXPECTS+=("$expect")
	done
}

# Validate required keys, apply defaults and enforce the timeout budget.
validate_conf() {
	local key budget
	for key in REPO BRANCH APP_ROOT SERVICES NODE_BIN; do
		[[ -n "${!key:-}" ]] || conf_error "$key is required"
	done
	# REPO lands in git argv: allow only forms that can't carry a password, query string or remote helper.
	[[ "$REPO" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[A-Za-z0-9._/~-]+$ ||
		"$REPO" =~ ^ssh://([A-Za-z0-9._-]+@)?[A-Za-z0-9.-]+(:[0-9]{1,5})?/[A-Za-z0-9._/~-]+$ ||
		"$REPO" =~ ^(file://)?/[A-Za-z0-9._/-]+$ ]] ||
		conf_error "REPO must be git@host:path, ssh://[user@]host[:port]/path or an absolute local path"
	git check-ref-format --branch "$BRANCH" >/dev/null 2>&1 || conf_error "BRANCH is not a valid branch name"
	[[ "$APP_ROOT" == /* && -d "$APP_ROOT" ]] || conf_error "APP_ROOT must be an existing absolute dir"
	[[ "$NODE_BIN" == /* && -d "$NODE_BIN" ]] || conf_error "NODE_BIN must be an existing absolute dir"
	ENABLED=${ENABLED:-yes}
	[[ "$ENABLED" == yes || "$ENABLED" == no ]] || conf_error "ENABLED must be yes or no"
	int_key POLL_INTERVAL 300
	int_key KEEP_RELEASES 3
	int_key HEALTH_TIMEOUT 60
	int_key STEP_TIMEOUT 600
	path_key APP_SUBDIR single
	path_key DB_DUMP_DIR single
	for key in WATCH_PATHS SHARED_PATHS_PRE SHARED_PATHS DB_DUMP_FILES; do path_key "$key"; done
	parse_services
	# 4 timed steps (fetch, archive, build, hook) + kill grace; per unit deploy+rollback: health, curl -m, restart timeout.
	budget=$((4 * (STEP_TIMEOUT + 10) + 2 * ${#UNITS[@]} * (HEALTH_TIMEOUT + 105) + 300))
	((budget <= MAX_BUDGET)) ||
		conf_error "timeout budget ${budget}s exceeds ${MAX_BUDGET}s; lower STEP_TIMEOUT, HEALTH_TIMEOUT or units"
}

# ---------- state and lock ----------

# Atomically write <content> to state/<name>: tmp file, fsync, rename, fsync dir. Non-zero on any failure.
write_state() {
	local final="$STATE_DIR/$1" tmp="$STATE_DIR/$1.tmp"
	printf '%s\n' "$2" >"$tmp" || return 1
	sync "$tmp" || return 1
	fault "tmp:$1" || return 1
	mv -f "$tmp" "$final" || return 1
	sync "$STATE_DIR" || return 1
	fault "write:$1" || return 1
}

# Check <file> byte-for-byte as exactly <n> newline-terminated lines (<=512 bytes, no NUL), then load LINES.
# Status: 0 ok, 1 missing/unreadable, 2 malformed. Contents are never sourced or evaluated.
read_lines() {
	local file=$1 n=$2 size
	[[ -f "$file" && -r "$file" ]] || return 1
	size=$(wc -c <"$file")
	((size <= 512)) || return 2
	(($(tr -d '\0' <"$file" | wc -c) == size)) || return 2
	(($(tr -cd '\n' <"$file" | wc -c) == n)) || return 2
	[[ -z "$(tail -c 1 "$file")" ]] || return 2
	mapfile -t LINES <"$file"
	((${#LINES[@]} == n)) || return 2
}

# Load state/<name> into STATE_VALUE if it is one line fully matching <regex>. Status: 0 ok, 1 absent, 2 invalid.
read_state() {
	local file="$STATE_DIR/$1"
	STATE_VALUE=''
	[[ -e "$file" || -L "$file" ]] || return 1
	[[ -f "$file" && -r "$file" ]] || die 1 "cannot read state file $file"
	read_lines "$file" 1 || return 2
	[[ "${LINES[0]}" =~ ^($2)$ ]] || return 2
	STATE_VALUE=${LINES[0]}
}

# Validate releases/<id>/.release (sha=, id=, built_at=; id matches its dir and the sha prefix); set RELEASE_SHA.
release_sha() {
	local id=$1
	read_lines "$RELEASES_DIR/$id/.release" 3 || return 1
	[[ "${LINES[0]}" =~ ^sha=($SHA_RE)$ ]] || return 1
	RELEASE_SHA=${BASH_REMATCH[1]}
	[[ "${LINES[1]}" == "id=$id" && "${LINES[2]}" =~ ^built_at=[0-9]{8}T[0-9]{6}Z$ &&
		"${id:0:12}" == "${RELEASE_SHA:0:12}" ]]
}

# Report who holds the lock; state/lock_owner is untrusted input, so parse strictly and never evaluate it.
report_lock_owner() {
	local line now pid since
	line=$(head -c 200 "$STATE_DIR/lock_owner" 2>/dev/null || true)
	now=$(date +%s)
	if [[ "$line" =~ ^pid=([0-9]{1,10})\ since=([0-9]{1,12})$ ]] && ((10#${BASH_REMATCH[2]} <= now)); then
		pid=${BASH_REMATCH[1]} since=$((10#${BASH_REMATCH[2]}))
		if ((now - since > STALE_LOCK_AFTER)); then
			log "WARN lock held by stale process $pid since $since"
		else
			log "lock held by pid $pid"
		fi
	else
		log "lock held (owner unknown)"
	fi
}

# Take state/.lock on fd 9 (children inherit it on purpose). Contention: tick exits 0, manual exits 75.
take_lock() {
	local rc=0
	exec 9>"$STATE_DIR/.lock" || die 1 "cannot open $STATE_DIR/.lock"
	flock -E 75 -w 5 9 || rc=$?
	if ((rc == 75)); then
		report_lock_owner
		[[ "$MODE" == --tick ]] && die 0 "busy: another run holds the lock"
		die 75 "busy: another run holds the lock"
	fi
	((rc == 0)) || die 1 "flock failed (rc $rc)"
	write_state lock_owner "pid=$$ since=$(date +%s)"
}

# --status: read-only, takes no lock and creates nothing.
show_status() {
	if [[ ! -d "$STATE_DIR" ]]; then
		echo "$PROJECT: not initialized"
		return 0
	fi
	echo "$PROJECT: status not implemented yet"
}

# EXIT trap: after any fetch attempt, stamp state/last_poll at run completion. Never hides an earlier failure.
# shellcheck disable=SC2317 # invoked via trap
on_exit() {
	local rc=$1
	[[ -n "${POLL_ATTEMPTED:-}" ]] || return 0
	if ! write_state last_poll "$(date +%s)"; then
		log "WARN could not record last_poll"
		((rc != 0)) || exit 1
	fi
}

# ---------- fetch and decide ----------

# Exit 0 while state/HOLD exists, logging its first line without control characters (max 200 chars).
check_hold() {
	[[ -e "$STATE_DIR/HOLD" ]] || return 0
	local reason
	reason=$(head -n 1 "$STATE_DIR/HOLD" 2>/dev/null | tr -d '[:cntrl:]' | head -c 200 || true)
	die 0 "held: ${reason:-no reason given}; run --resume to clear"
}

# --tick only: exit 0 quietly when disabled or POLL_INTERVAL hasn't passed since state/last_poll.
tick_gate() {
	[[ "$ENABLED" == yes ]] || exit 0
	local rc=0 now last
	read_state last_poll '[0-9]{1,12}' || rc=$?
	((rc == 0)) || return 0 # absent or invalid: poll now
	now=$(date +%s)
	last=$((10#$STATE_VALUE))
	((last <= now)) || return 0 # future: poll now
	((now - last >= POLL_INTERVAL)) || exit 0
}

# Fetch BRANCH from REPO into repo.git under STEP_TIMEOUT and set NEW to the fetched tip.
fetch() {
	local rc=0
	printf -v GIT_SSH_COMMAND 'ssh -i %q -o IdentitiesOnly=yes -o UserKnownHostsFile=%q -o StrictHostKeyChecking=yes -o BatchMode=yes' \
		"$ETC_DIR/keys/$PROJECT" "$ETC_DIR/known_hosts"
	export GIT_SSH_COMMAND GIT_TERMINAL_PROMPT=0
	POLL_ATTEMPTED=1
	timeout -k 10 "$STEP_TIMEOUT" git -C "$REPO_DIR" fetch --no-tags --quiet -- "$REPO" \
		"+refs/heads/$BRANCH:refs/heads/$BRANCH" || rc=$?
	((rc == 0)) || die 1 "WARN fetch failed (rc $rc)"
	NEW=$(git -C "$REPO_DIR" rev-parse --verify --quiet "refs/heads/$BRANCH^{commit}") ||
		die 1 "fetched ref refs/heads/$BRANCH is missing"
	[[ "$NEW" =~ ^$SHA_RE$ ]] || die 1 "unexpected sha for refs/heads/$BRANCH"
}

# Set CUR to the live release's sha (empty before the first deploy); corrupt deployed state is fatal.
load_current() {
	local rc=0
	CUR='' DEPLOYED_ID=''
	read_state deployed "$ID_RE" || rc=$?
	((rc != 1)) || return 0
	((rc == 0)) || die 1 "corrupt state: state/deployed is invalid"
	DEPLOYED_ID=$STATE_VALUE
	release_sha "$DEPLOYED_ID" || die 1 "corrupt state: releases/$DEPLOYED_ID/.release is missing or invalid"
	CUR=$RELEASE_SHA
}

# Decide whether NEW gets deployed; logs one "decide:" line. Returns to deploy, exits 0 to skip.
decide() {
	local rc=0 rejected='' paths
	load_current
	if [[ "$MODE" == --force ]]; then
		log "decide: deploy ${NEW:0:12} (forced)"
		return 0
	fi
	read_state rejected "$SHA_RE" || rc=$?
	case "$rc" in
	0) rejected=$STATE_VALUE ;;
	2) log "WARN ignoring invalid state/rejected" ;;
	esac
	[[ "$NEW" != "$rejected" ]] || die 0 "decide: skip (${NEW:0:12} was rejected)"
	if [[ -z "$CUR" ]]; then
		log "decide: deploy ${NEW:0:12} (first deploy)"
		return 0
	fi
	[[ "$NEW" != "$CUR" ]] || die 0 "decide: skip (up to date at ${CUR:0:12})"
	if [[ -n "${WATCH_PATHS:-}" ]]; then
		read -ra paths <<<"$WATCH_PATHS"
		rc=0
		git -C "$REPO_DIR" diff --quiet "$CUR" "$NEW" -- "${paths[@]}" 2>/dev/null || rc=$?
		case "$rc" in
		0) die 0 "decide: skip (no changes under WATCH_PATHS since ${CUR:0:12})" ;;
		1) ;;
		*) log "WARN watch diff failed (rc $rc), treating as changed" ;;
		esac
	fi
	log "decide: deploy ${NEW:0:12} (new commit)"
}

# ---------- main ----------

# Sanity checks, conf, lock, then the selected mode.
main() {
	trap 'on_exit "$?"' EXIT
	parse_args "$@"
	[[ "$(id -u)" != 0 ]] || die 1 "refusing to run as root"
	[[ "$PROJECT" =~ ^[a-z0-9-]+$ ]] || die 64 "invalid project name (allowed: a-z 0-9 -)"
	CONF="$ETC_DIR/$PROJECT.conf"
	[[ -e "$CONF" || -L "$CONF" ]] || die 1 "conf not found: $CONF"
	check_trusted_path "$CONF"
	[[ -f "$CONF" ]] || die 1 "conf is not a regular file: $CONF"
	load_conf
	validate_conf
	STATE_DIR="$APP_ROOT/state" RELEASES_DIR="$APP_ROOT/releases" REPO_DIR="$APP_ROOT/repo.git"
	if [[ "$MODE" == --status ]]; then
		show_status
		exit 0
	fi
	mkdir -p "$RELEASES_DIR" "$STATE_DIR"
	chmod 750 "$STATE_DIR"
	take_lock
	[[ -d "$REPO_DIR" ]] || git init -q --bare "$REPO_DIR"
	# Reconcile goes here (phase f): first, before HOLD and the tick gate, in every locking mode.
	case "$MODE" in
	--tick | --deploy | --force)
		check_hold
		[[ "$MODE" != --tick ]] || tick_gate
		fetch
		decide
		die 1 "build not implemented yet"
		;;
	*) die 1 "$MODE: not implemented yet" ;;
	esac
}

main "$@"
