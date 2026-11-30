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

# ---------- main ----------

# Sanity checks, conf, lock, then the selected mode.
main() {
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
	die 1 "$MODE: not implemented yet"
}

main "$@"
