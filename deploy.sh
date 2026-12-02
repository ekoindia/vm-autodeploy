#!/usr/bin/env bash
# vm-autodeploy: git-poll auto-deploy for Node.js apps on shared VMs. Spec: docs/PLAN.md.
# Usage: deploy.sh <project> [--tick|--deploy|--redeploy|--force|--rollback [id]|--hold [reason...]|--resume|
#                              --import-db|--db-baseline <sha>|--status|--summary];  deploy.sh --help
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
UNIT_RE='[A-Za-z0-9][A-Za-z0-9@._-]{0,79}'
UNIT_STATE_RE="$ID_RE( $ID_RE){0,7}" # state/unit.<u>: up to 8 candidate releases, target first
REASON_CHARS='A-Za-z0-9 ._:@/=(),-'
JOURNAL_RE="op=(deploy|rollback) phase=[a-z-]+(:$UNIT_RE)? old=(-|$ID_RE) new=(-|$ID_RE) unit=(-|$UNIT_RE) hook=(no|yes) ts=[0-9]{1,12}( failed=[a-z-]+(:$UNIT_RE)? reason=[$REASON_CHARS]{0,200})?"
LAST_RESULT_RE="[0-9]{1,12} (deployed|restarted|restart-failed|build-failed|refused|rolled-back|held|manual-rollback) (-|$ID_RE|[0-9a-f]{12})"
# The whole --summary line. Literal on purpose: vm-autodeploy carries a byte-identical copy (a test compares them).
SUMMARY_RE='^summary v1 enabled=(yes|no) held=(yes|no) live=(-|invalid|unreadable|[0-9a-f]{12}-[0-9]{8}T[0-9]{6}-[0-9a-f]{4}) (result=(deployed|restarted|restart-failed|build-failed|refused|rolled-back|held|manual-rollback) result_at=[0-9]{1,12} result_ref=(-|[0-9a-f]{12}|[0-9a-f]{12}-[0-9]{8}T[0-9]{6}-[0-9a-f]{4})|result=(-|invalid|unreadable) result_at=- result_ref=-) last_poll=(-|invalid|unreadable|[0-9]{1,12})$'
JOURNAL_OP=deploy
JOURNAL_HOOK=no
declare -A FAULT_COUNTS=()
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
	die 64 "usage: deploy.sh <project> [--tick|--deploy|--redeploy|--force|--rollback [id]|--hold [reason...]|--resume|--import-db|--db-baseline <sha>|--status|--summary]"
}

# Print the help text to stdout.
show_help() {
	cat <<'EOF'
usage: deploy.sh <project> [mode]
       deploy.sh -h | --help

Git-poll auto-deploy for one project. Runs as the project's deploy user (deploy-<project>), never as root.
Operators: use `sudo vm-autodeploy` (list projects, logs, all projects at once), or
`sudo -u deploy-<project> /opt/vm-autodeploy/deploy.sh <project> <mode>`.

Modes:
  --tick               timer run (the default): poll once POLL_INTERVAL has passed, deploy if the branch moved
  --deploy             fetch now; deploy if the branch moved
  --redeploy           fetch now; deploy if the branch moved, else restart the live release (no rebuild)
  --force              fetch and rebuild the branch tip as a new release, even if unchanged or rejected
  --rollback [id]      make release <id> (default: previous) live; leaves the project held
  --hold [reason]      pause deploys
  --resume             un-pause deploys once one release is consistently live
  --import-db          run the DB dump hook for the release current points at (stays held)
  --db-baseline <sha>  record which commit the DB matches, without importing
  --status             print the project's state (read-only, no lock)
  --summary            print one machine-readable state line (read-only, no lock)

Exit: 0 ok, skipped or busy tick; 1 refusal or failure; 64 usage; 75 busy (another run holds the lock).
EOF
}

# Fault-injection point; a no-op in the installed tool. Tests target "<id>" (every occurrence) or "<id>#<n>".
fault() {
	FAULT_COUNTS[$1]=$((${FAULT_COUNTS[$1]:-0} + 1))
	test_hook "$1" && test_hook "$1#${FAULT_COUNTS[$1]}"
}

# ---------- arguments and conf ----------

# Parse argv into PROJECT, MODE and MODE_ARGS; usage error on anything malformed.
parse_args() {
	if (($# == 0)); then
		show_help
		exit 64
	fi
	case "$1" in
	-h | --help)
		show_help
		exit 0
		;;
	esac
	PROJECT=$1
	MODE=${2:---tick}
	MODE_ARGS=("${@:3}")
	case "$MODE" in
	--tick | --deploy | --redeploy | --force | --resume | --import-db | --status | --summary)
		((${#MODE_ARGS[@]} == 0)) || usage
		;;
	--rollback) ((${#MODE_ARGS[@]} <= 1)) || usage ;;
	--db-baseline) { ((${#MODE_ARGS[@]} == 1)) && [[ "${MODE_ARGS[0]}" =~ ^[0-9a-f]{7,40}$ ]]; } || usage ;;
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
	unset -f build post_switch mysql_dump_import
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

# Refuse path-list entries that are absolute, start with ':' or contain a . or .. component; "single" allows one.
path_key() {
	local key=$1 single=${2:-} entry entries
	read -ra entries <<<"${!key:-}"
	[[ -z "$single" || ${#entries[@]} -le 1 ]] || conf_error "$key must be a single path"
	for entry in "${entries[@]}"; do
		[[ "$entry" != /* && "$entry" != :* && "/$entry/" != */../* && "/$entry/" != */./* ]] ||
			conf_error "$key: invalid path $entry"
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
		[[ "$unit" =~ ^$UNIT_RE$ ]] || conf_error "SERVICES: invalid unit name (max 80 chars, starts alphanumeric)"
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
	if declare -F mysql_dump_import >/dev/null; then validate_db_conf; fi
	parse_services
	# 4 timed steps (fetch, archive, build, hook) + kill grace; per unit deploy+rollback: health, curl -m, restart timeout.
	budget=$((4 * (STEP_TIMEOUT + 10) + 2 * ${#UNITS[@]} * (HEALTH_TIMEOUT + 105) + 300))
	((budget <= MAX_BUDGET)) ||
		conf_error "timeout budget ${budget}s exceeds ${MAX_BUDGET}s; lower STEP_TIMEOUT, HEALTH_TIMEOUT or units"
}

# The conf sourced hooks/mysql-dump-import.sh: require its keys. DB_CNF is checked to exist, never read.
validate_db_conf() {
	local key entry entries schema_re='^[A-Za-z0-9_$]+$'
	for key in DB_DUMP_DIR DB_DUMP_FILES DB_BACKUP_SCHEMAS DB_CNF; do
		[[ -n "${!key:-}" ]] || conf_error "$key is required with the DB hook"
	done
	[[ "$DB_CNF" == /* && -f "$DB_CNF" ]] || conf_error "DB_CNF must be an existing file, absolute path"
	read -ra entries <<<"$DB_BACKUP_SCHEMAS"
	for entry in "${entries[@]}"; do
		[[ "$entry" =~ $schema_re ]] || conf_error "DB_BACKUP_SCHEMAS: invalid schema name"
	done
	read -ra entries <<<"$DB_DUMP_FILES"
	for entry in "${entries[@]}"; do
		[[ "$entry" == "${DB_DUMP_DIR%/}"/* ]] || conf_error "DB_DUMP_FILES: $entry is not under DB_DUMP_DIR"
	done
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

# Check <file> byte-for-byte as exactly <n> newline-terminated lines (<= [max] bytes, default 512, no NUL), then
# load LINES. Status: 0 ok, 1 missing/unreadable, 2 malformed. Contents are never sourced or evaluated.
read_lines() {
	local file=$1 n=$2 max=${3:-512} size
	[[ -f "$file" && ! -L "$file" && -r "$file" ]] || return 1
	size=$(wc -c <"$file")
	((size <= max)) || return 2
	(($(tr -d '\0' <"$file" | wc -c) == size)) || return 2
	(($(tr -cd '\n' <"$file" | wc -c) == n)) || return 2
	[[ -z "$(tail -c 1 "$file")" ]] || return 2
	mapfile -t LINES <"$file"
	((${#LINES[@]} == n)) || return 2
}

# Load state/<name> into STATE_VALUE if it is one line fully matching <regex> (max [bytes], default 512).
# Status: 0 ok, 1 absent, 2 invalid.
read_state() {
	local file="$STATE_DIR/$1"
	STATE_VALUE=''
	[[ -e "$file" || -L "$file" ]] || return 1
	[[ -f "$file" && -r "$file" ]] || die 1 "cannot read state file $file"
	read_lines "$file" 1 "${3:-512}" || return 2
	[[ "${LINES[0]}" =~ ^($2)$ ]] || return 2
	STATE_VALUE=${LINES[0]}
}

# Validate releases/<id>/.release (sha=, id=, built_at=; id matches its dir and the sha prefix); set RELEASE_SHA.
release_sha() {
	local id=$1
	[[ -d "$RELEASES_DIR/$id" && ! -L "$RELEASES_DIR/$id" ]] || return 1
	read_lines "$RELEASES_DIR/$id/.release" 3 || return 1
	[[ "${LINES[0]}" =~ ^sha=($SHA_RE)$ ]] || return 1
	RELEASE_SHA=${BASH_REMATCH[1]}
	[[ "${LINES[1]}" == "id=$id" && "${LINES[2]}" =~ ^built_at=[0-9]{8}T[0-9]{6}Z$ &&
		"${id:0:12}" == "${RELEASE_SHA:0:12}" ]]
}

# Write the journal record for <phase> from JOURNAL_OP, OLD_ID, NEW_ID, JOURNAL_HOOK and an optional <unit> (PLAN §7).
journal() {
	write_state journal \
		"op=$JOURNAL_OP phase=$1 old=${OLD_ID:--} new=${NEW_ID:--} unit=${2:--} hook=$JOURNAL_HOOK ts=$(date +%s)"
}

# Remove state/<name> durably (rm, dir fsync); a missing file is fine. Non-zero on failure.
clear_state() {
	rm -f -- "$STATE_DIR/$1" || return 1
	sync -- "$STATE_DIR" || return 1
	fault "clear:$1" || return 1
}

# Print <text> as a HOLD/journal reason: secrets masked first, then only [REASON_CHARS], max 200 chars.
# A mask failure suppresses the text rather than passing it through.
sanitize() {
	local masked
	masked=$(printf '%s\n' "$1" | mask) || masked='(reason suppressed: mask failed)'
	printf '%s' "$masked" | tr -c "$REASON_CHARS" '_' | head -c 200
}

# Stop with a terminal "held" journal record (failed phase + reason), then HOLD and a CRIT alert. Exits 1.
hold_deploy() {
	local failed=$1 reason
	reason=$(sanitize "$2")
	write_state journal "op=$JOURNAL_OP phase=held old=${OLD_ID:--} new=${NEW_ID:--} unit=- hook=$JOURNAL_HOOK ts=$(date +%s) failed=$failed reason=$reason" ||
		die 1 "cannot write the held journal record"
	write_state HOLD "$reason" || die 1 "cannot write HOLD"
	record_result held "${NEW_ID:-}"
	alert CRIT "held: $reason"
	stamp_hold
	exit 1
}

# Record this deployment attempt's outcome as state/last_result ("<epoch> <result> <ref>") for --status and --summary.
# Written after the terminal journal record and never read by recovery, so a failed write only warns.
record_result() { write_state last_result "$(date +%s) $1 ${2:--}" || log "WARN could not record last_result"; }

# Record that a HOLD alert just went out (state/alerted_hold_at), so the hourly re-alert counts from now.
stamp_hold() { write_state alerted_hold_at "$(date +%s)" || log "WARN could not record alerted_hold_at"; }

# Log an alert (secrets masked) to stderr, journald (logger) and the webhook. LEVEL is INFO, WARN or CRIT.
alert() {
	local level=$1 prio=crit line
	shift
	case "$level" in
	INFO) prio=info ;;
	WARN) prio=warning ;;
	esac
	line=$(printf '%s\n' "[$level] ${HOSTNAME:-unknown} $PROJECT: $*" | mask) ||
		line="[$level] $PROJECT: (alert text suppressed: mask failed)"
	log "$line"
	logger -t vm-autodeploy -p "user.$prio" -- "$line" 2>/dev/null || true
	send_webhook "$line"
}

# POST {"text": <line>} to the URL in ALERT_WEBHOOK_FILE. The URL reaches curl only on stdin (-K -), never argv or
# logs; every control byte is \u-escaped (byte-wise, LC_ALL=C). Failures are logged and ignored.
send_webhook() {
	local LC_ALL=C text=$1 url i hex ctl esc bs="\\" q='"' rc=0
	local url_re='^https?://[^"\\[:space:][:cntrl:]]+$'
	[[ -n "${ALERT_WEBHOOK_FILE:-}" ]] || return 0
	if ! read_lines "$ALERT_WEBHOOK_FILE" 1 2048 || ! [[ "${LINES[0]}" =~ $url_re ]]; then
		log "webhook skipped: ALERT_WEBHOOK_FILE is unreadable or not one http(s) URL"
		return 0
	fi
	url=${LINES[0]}
	text=${text//"$bs"/"$bs$bs"}
	text=${text//"$q"/"$bs$q"}
	for i in {1..31} 127; do
		printf -v hex '%02x' "$i"
		printf -v ctl '%b' "\\x$hex"
		printf -v esc '\\u%04x' "$i"
		text=${text//"$ctl"/"$esc"}
	done
	printf 'url = "%s"\n' "$url" | curl -q -s -o /dev/null -m 5 -K - -H 'Content-Type: application/json' \
		--data-binary "{\"text\":\"$text\"}" 2>/dev/null || rc=$?
	((rc == 0)) || log "webhook delivery failed (rc $rc)"
}

# Alert at most once an hour per <key> (state/alerted_<key>_at); a suppressed alert is still logged.
alert_throttled() {
	local key=$1 rc=0 now
	shift
	now=$(date +%s)
	read_state "alerted_${key}_at" '[0-9]{1,12}' || rc=$?
	if ((rc == 0)) && ((10#$STATE_VALUE <= now && now - 10#$STATE_VALUE < 3600)); then
		log "[$1] $PROJECT: ${*:2} (alert suppressed: sent within the last hour)"
		return 0
	fi
	alert "$@"
	write_state "alerted_${key}_at" "$now" || log "WARN could not record alerted_${key}_at"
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

# Print HOLD's first line for logs: secrets masked, control characters stripped, max 200 chars.
hold_reason() {
	local reason
	reason=$(head -n 1 -- "$STATE_DIR/HOLD" 2>/dev/null | mask | tr -d '[:cntrl:]' | head -c 200) || true
	printf '%s' "${reason:-no reason given}"
}

# Exit 0 while state/HOLD exists, re-alerting CRIT at most hourly.
check_hold() {
	[[ -e "$STATE_DIR/HOLD" || -L "$STATE_DIR/HOLD" ]] || return 0
	local reason
	reason=$(hold_reason)
	alert_throttled hold CRIT "held: $reason"
	die 0 "held: $reason; run --resume to clear"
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
	if ((rc != 0)); then
		alert_throttled fetch WARN "fetch failed (rc $rc)"
		exit 1
	fi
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
	[[ "$NEW" != "$rejected" ]] || skip "${NEW:0:12} was rejected"
	if [[ -z "$CUR" ]]; then
		log "decide: deploy ${NEW:0:12} (first deploy)"
		return 0
	fi
	[[ "$NEW" != "$CUR" ]] || skip "up to date at ${CUR:0:12}"
	if [[ -n "${WATCH_PATHS:-}" ]]; then
		read -ra paths <<<"$WATCH_PATHS"
		rc=0
		git -C "$REPO_DIR" diff --quiet "$CUR" "$NEW" -- "${paths[@]}" 2>/dev/null || rc=$?
		case "$rc" in
		0) skip "no changes under WATCH_PATHS since ${CUR:0:12}" ;;
		1) ;;
		*) log "WARN watch diff failed (rc $rc), treating as changed" ;;
		esac
	fi
	log "decide: deploy ${NEW:0:12} (new commit)"
}

# Nothing to deploy (<reason>): --redeploy restarts the live release instead; every other mode exits 0.
skip() {
	[[ "$MODE" == --redeploy ]] || die 0 "decide: skip ($1)"
	log "decide: restart ($1)"
	restart_live
}

# ---------- reconcile ----------

# Start of every locking run: drop leftover raw step logs, then recover an interrupted operation (PLAN §7).
reconcile() {
	local rc=0 op phase old new hook
	rm -f -- "$STATE_DIR"/step.* "$STATE_DIR"/mask.* || die 1 "cannot remove leftover step logs"
	read_state journal "$JOURNAL_RE" 1024 || rc=$?
	((rc != 1)) || return 0
	((rc == 0)) || die 1 "corrupt state: journal is invalid"
	read -r op phase old new _ hook _ <<<"$STATE_VALUE"
	op=${op#op=} phase=${phase#phase=} old=${old#old=} new=${new#new=} hook=${hook#hook=}
	case "$op/$phase" in
	*/done) ;;
	*/held) recover_held ;;
	deploy/building) recover_building "$old" "$new" ;;
	deploy/*) recover_deploy "$phase" "$old" "$new" "$hook" ;;
	rollback/rolling-back) recover_rollback "$old" "$new" ;;
	*) die 1 "corrupt state: unexpected journal record $op/$phase" ;;
	esac
}

# Journal op=rollback rolling-back: check the record is exactly what manual_rollback writes, redo it, then stop
# (still held) whatever the mode, so a --resume that triggered the recovery can't clear the HOLD in the same run.
recover_rollback() {
	local target=$1 from=$2
	if [[ "$STATE_VALUE" != "op=rollback phase=rolling-back old=$target new=$from unit=- hook=no ts="* ||
		"$STATE_VALUE" == *" failed="* ]] || ! release_sha "$target"; then
		die 1 "corrupt state: journal rollback record is invalid"
	fi
	log "recovering interrupted rollback to $target"
	manual_rollback "$target" "${from#-}"
	die 0 "recovered interrupted manual rollback to $target; held until --resume"
}

# Journal switching..committing (op=deploy): validate the record before any side effect, then roll back to old,
# hold (first deploy, or post_switch may have run) or replay the commit (PLAN §7). Rollback and hold exit 1.
recover_deploy() {
	local phase=$1 old=$2 new=$3
	JOURNAL_OP=deploy JOURNAL_HOOK=$4 OLD_ID=${old#-} NEW_ID=$new
	if [[ "$new" == "$old" ]] || ! release_sha "$new"; then
		die 1 "corrupt state: journal $phase names no valid new release"
	fi
	NEW_SHA=$RELEASE_SHA
	load_current
	[[ "$DEPLOYED_ID" == "$OLD_ID" || ("$phase" == committing && "$DEPLOYED_ID" == "$new") ]] ||
		die 1 "corrupt state: journal old=$old does not match deployed"
	log "recovering interrupted $phase of $new"
	case "$phase" in
	committing)
		[[ "$(readlink -- "$APP_ROOT/current")" == "$RELEASES_DIR/$new" ]] ||
			die 1 "corrupt state: journal committing but current is not $new"
		[[ -z "$OLD_ID" ]] || release_sha "$OLD_ID" || die 1 "corrupt state: journal committing names no valid old release"
		commit_release
		;;
	importing | imported) hold_deploy "$phase" "deploy of $new interrupted at $phase; DB state unknown, link left on it" ;;
	switching | restarting:* | rolling-back)
		[[ -n "$OLD_ID" ]] || hold_deploy "$phase" "first deploy of $new interrupted at $phase"
		[[ "$JOURNAL_HOOK" == no ]] || hold_deploy "$phase" "deploy of $new interrupted after post_switch; link left on it"
		rollback_deploy "interrupted at $phase"
		;;
	*) die 1 "corrupt state: unknown journal phase $phase" ;;
	esac
}

# Journal "held": recreate HOLD from the record's reason if it went missing; nothing else.
recover_held() {
	local reason="held (see state/journal)"
	[[ "$STATE_VALUE" != *" reason="* ]] || reason=${STATE_VALUE#* reason=}
	[[ -e "$STATE_DIR/HOLD" ]] || write_state HOLD "$reason" || die 1 "cannot write HOLD"
}

# Journal "building": remove the staging dir and the unpublished release (never the deployed one); mark done.
recover_building() {
	local old=$1 new=$2
	[[ "$new" != - ]] || die 1 "corrupt state: journal building without a release id"
	load_current
	[[ "$old" == "${DEPLOYED_ID:--}" ]] || die 1 "corrupt state: journal old=$old does not match deployed"
	log "recovering interrupted build $new"
	if [[ "$new" != "$DEPLOYED_ID" ]]; then
		if ! { rm -rf -- "${RELEASES_DIR:?}/.staging-$new" "${RELEASES_DIR:?}/$new" && sync -- "$RELEASES_DIR"; }; then
			die 1 "cannot remove interrupted build $new"
		fi
	fi
	JOURNAL_OP=deploy JOURNAL_HOOK=no OLD_ID=$old NEW_ID=$new
	journal "done"
	record_result build-failed "$new"
}

# ---------- build ----------

# True if <path> resolves (symlinks followed, missing tail allowed) strictly below <base>; "base-ok" also allows <base>.
inside() {
	local base path
	base=$(readlink -f -- "$1") || return 1
	path=$(readlink -m -- "$2") || return 1
	[[ "$path" == "$base"/* || ("${3:-}" == base-ok && "$path" == "$base") ]]
}

# Mask likely secrets in step output (stdin to stdout). Best effort, patterns only: see PLAN §4.
mask() {
	local q="[\"']?" key='(password|passwd|pwd|secret|token|api[_-]?key)'
	sed -E -e "s/(${key}${q}[[:space:]]*[=:][[:space:]]*${q})[^[:space:]\"'&,;]+/\\1***/Ig" \
		-e 's#([A-Za-z][A-Za-z0-9+.-]*://)[^/[:space:]]*@#\1***@#g'
}

# True while process group <pgid> has a live (non-zombie) member; a pgrep error counts as live (fail safe).
live_members() {
	local pids pid rc=0
	pids=$(pgrep -g "$1") || rc=$?
	((rc != 1)) || return 1
	((rc == 0)) || return 0
	for pid in $pids; do
		[[ "$(ps -o stat= -p "$pid" 2>/dev/null)" == *Z* ]] || return 0
	done
	return 1
}

# Run conf function <fn> [args...] in <dir> as its own timed process group (setsid: $! is the group id), reap
# whatever it left behind, then print its output masked. Returns the step's status.
run_step() {
	local fn=$1 dir=$2 raw masked pid rc=0
	shift 2
	raw=$(mktemp "$STATE_DIR/step.XXXXXX") || return 1
	export PROJECT APP_ROOT STATE_DIR RELEASE_DIR NEW_SHA NEW_ID OLD_SHA OLD_ID
	# shellcheck disable=SC2016 # $1..$3 expand in the child shell
	PATH="$NODE_BIN:$PATH" setsid timeout -k 10 "$STEP_TIMEOUT" bash -c 'set -Eeo pipefail
		source "$1"
		cd "$2"
		declare -F build >/dev/null || build() { npm ci && npm run build --if-present; }
		"$3" "${@:4}"' _ "$CONF" "$dir" "$fn" "$@" >"$raw" 2>&1 </dev/null &
	pid=$!
	wait "$pid" || rc=$?
	kill -KILL -- "-$pid" 2>/dev/null || true
	for _ in {1..50}; do
		live_members "$pid" || break
		sleep 0.1
	done
	if live_members "$pid"; then
		log "$fn left processes that could not be killed"
		((rc != 0)) || rc=1
	fi
	masked=$(mktemp "$STATE_DIR/mask.XXXXXX") || return 1
	if mask <"$raw" >"$masked" && fault step:mask; then
		cat -- "$masked" >&2
	else
		log "$fn output suppressed (mask failed)"
		((rc != 0)) || rc=1
	fi
	rm -f -- "$raw" "$masked"
	return "$rc"
}

# Status 1 if .gitattributes blob <oid> has a non-comment `filter=lfs` token (any case), 2 on git error, else 0.
lfs_attrs() {
	local blob line tok tokens
	blob=$(git -C "$REPO_DIR" cat-file blob "$1") || return 2
	while IFS= read -r line; do
		line=${line%$'\r'}
		if [[ "$line" =~ ^[[:space:]]*# ]]; then continue; fi
		read -ra tokens <<<"$line"
		for tok in "${tokens[@]}"; do
			if [[ "${tok,,}" == filter=lfs ]]; then return 1; fi
		done
	done <<<"$blob"
	return 0
}

# Inspect commit NEW for what git archive can't carry (submodules, .gitmodules, LFS); REFUSAL names it.
# Status 0 clean, 1 refused, 2 inspection error (fails closed).
check_commit() {
	local list rec meta path mode oid rc=0
	REFUSAL=''
	list=$(mktemp "$STATE_DIR/step.XXXXXX") || return 2
	git -C "$REPO_DIR" ls-tree -r -z --full-tree "$NEW" >"$list" || rc=2
	while ((rc == 0)) && IFS= read -r -d '' rec; do
		meta=${rec%%$'\t'*} path=${rec#*$'\t'}
		read -r mode _ oid <<<"$meta"
		if [[ "$mode" == 160000 ]]; then
			REFUSAL="submodule entry ${path//[[:cntrl:]]/?}" rc=1
		elif [[ "$path" == .gitmodules ]]; then
			REFUSAL=".gitmodules" rc=1
		elif [[ "${path##*/}" == .gitattributes ]]; then
			lfs_attrs "$oid" || rc=$?
			((rc != 1)) || REFUSAL="LFS filter in ${path//[[:cntrl:]]/?}"
		fi
	done <"$list"
	rm -f -- "$list"
	return "$rc"
}

# Link each path in <list> from APP_ROOT/shared into <staging>; on refusal set FAIL_REASON and return 1.
link_shared() {
	local staging=$1 entry entries src dest
	read -ra entries <<<"$2"
	for entry in "${entries[@]}"; do
		src="$APP_ROOT/shared/$entry" dest="$staging/$entry"
		if ! [[ -e "$src" ]] || ! inside "$APP_ROOT/shared" "$src"; then
			FAIL_REASON="shared path $entry: source missing or outside shared/"
			return 1
		fi
		if ! inside "$staging" "$(dirname -- "$dest")" base-ok; then
			FAIL_REASON="shared path $entry escapes the release dir"
			return 1
		fi
		if ! { mkdir -p -- "$(dirname -- "$dest")" && rm -rf -- "$dest" && ln -s -- "$src" "$dest"; }; then
			FAIL_REASON="cannot link shared path $entry"
			return 1
		fi
	done
}

# Clean up a failed build (staging and any unpublished release), alert (throttled) and exit 1.
# If cleanup fails the journal stays "building", so the next run's reconcile finishes it.
build_failed() {
	if ! { rm -rf -- "${RELEASES_DIR:?}/.staging-$NEW_ID" "${RELEASES_DIR:?}/$NEW_ID" && sync -- "$RELEASES_DIR"; }; then
		die 1 "build of ${NEW:0:12} failed ($1); cleanup failed, the next run retries it"
	fi
	journal "done" || die 1 "build of ${NEW:0:12} failed ($1); cannot write the journal"
	record_result build-failed "${NEW:0:12}"
	alert_throttled build WARN "build of ${NEW:0:12} failed: $1"
	exit 1
}

# Mark NEW rejected and stop: it holds something git archive can't carry. No HOLD; a fixed commit deploys.
refuse_commit() {
	rm -rf -- "$RELEASES_DIR/.staging-$NEW_ID" || die 1 "cannot remove the staging dir"
	write_state rejected "$NEW" || die 1 "cannot record the rejected sha"
	journal "done" || die 1 "cannot write the journal"
	record_result refused "${NEW:0:12}"
	alert CRIT "refusing ${NEW:0:12}: $REFUSAL (git archive can't carry submodules or LFS); marked rejected"
	exit 1
}

# Build NEW into releases/<NEW_ID> through releases/.staging-<NEW_ID> (PLAN §8 step 5). Exits 1 on failure.
build_release() {
	local ts staging dir rc=0
	OLD_ID=$DEPLOYED_ID OLD_SHA=$CUR NEW_SHA=$NEW JOURNAL_OP=deploy
	while :; do
		ts=$(date -u +%Y%m%dT%H%M%S)
		printf -v NEW_ID '%s-%s-%04x' "${NEW:0:12}" "$ts" "$((RANDOM % 65536))"
		staging="$RELEASES_DIR/.staging-$NEW_ID"
		[[ -e "$RELEASES_DIR/$NEW_ID" || -L "$RELEASES_DIR/$NEW_ID" || -e "$staging" || -L "$staging" ]] || break
	done
	RELEASE_DIR=$staging
	journal building
	mkdir -- "$staging" || build_failed "cannot create the staging dir"
	check_commit || rc=$?
	((rc != 1)) || refuse_commit
	((rc == 0)) || build_failed "cannot inspect the commit"
	# shellcheck disable=SC2016 # $1..$3 expand in the child shell
	timeout -k 10 "$STEP_TIMEOUT" bash -c 'set -o pipefail
		git -C "$1" archive --format=tar "$2" | tar -x --no-same-owner --no-same-permissions -f - -C "$3"' \
		_ "$REPO_DIR" "$NEW" "$staging" || build_failed "archive failed (rc $?)"
	fault build:extracted || build_failed "fault build:extracted"
	link_shared "$staging" "${SHARED_PATHS_PRE:-}" || build_failed "$FAIL_REASON"
	dir=$staging
	if [[ -n "${APP_SUBDIR:-}" ]]; then
		dir="$staging/$APP_SUBDIR"
		if ! [[ -d "$dir" ]] || ! inside "$staging" "$dir"; then
			build_failed "APP_SUBDIR $APP_SUBDIR is missing or escapes the release dir"
		fi
	fi
	run_step build "$dir" || build_failed "build step failed (rc $?)"
	link_shared "$staging" "${SHARED_PATHS:-}" || build_failed "$FAIL_REASON"
	# Never write through a link: drop whatever the repo or build put at .release, then create it exclusively.
	if ! { rm -rf -- "$staging/.release" &&
		(set -o noclobber && printf 'sha=%s\nid=%s\nbuilt_at=%sZ\n' "$NEW" "$NEW_ID" "$ts" >"$staging/.release") &&
		sync -- "$staging/.release"; }; then
		build_failed "cannot write .release"
	fi
	mv -T -- "$staging" "$RELEASES_DIR/$NEW_ID" || build_failed "cannot publish the release"
	RELEASE_DIR="$RELEASES_DIR/$NEW_ID"
	fault build:renamed || build_failed "fault build:renamed"
	sync -- "$RELEASES_DIR" || build_failed "cannot sync the releases dir"
	fault build:synced || build_failed "fault build:synced"
	log "built $NEW_ID"
}

# ---------- switch, restart, rollback, commit, prune ----------

# Add <id> to state/unit.<unit> (target first, earlier candidates kept, max 8). Returns 2 on overflow.
# The file records which releases the unit may be running (intent), so prune never removes one in use.
pin_unit() {
	local unit=$1 id=$2 rc=0 ids=() out cand
	read_state "unit.$unit" "$UNIT_STATE_RE" || rc=$?
	case "$rc" in
	0) read -ra ids <<<"$STATE_VALUE" ;;
	1) ;;
	*) die 1 "corrupt state: state/unit.$unit is invalid" ;;
	esac
	out=("$id")
	for cand in "${ids[@]}"; do
		if [[ "$cand" != "$id" ]]; then out+=("$cand"); fi
	done
	((${#out[@]} <= 8)) || return 2
	write_state "unit.$unit" "${out[*]}" || die 1 "cannot write state/unit.$unit"
}

# Before any switch of current: pin <id> for every unit that could follow the link (configured units and every
# existing state/unit.* file, since a removed unit may still be running). Sets OVERFLOW_UNIT and returns 2 on overflow.
pin_all() {
	local unit file
	local -A units=()
	for unit in "${UNITS[@]}"; do units[$unit]=1; done
	for file in "$STATE_DIR"/unit.*; do
		if [[ -f "$file" && "$file" != *.tmp ]]; then units[${file##*/unit.}]=1; fi
	done
	for unit in "${!units[@]}"; do
		[[ "$unit" =~ ^$UNIT_RE$ ]] || die 1 "corrupt state: unexpected file state/unit.$unit"
		if ! pin_unit "$unit" "$1"; then
			OVERFLOW_UNIT=$unit
			return 2
		fi
	done
}

# Point current at releases/<id> atomically (tmp link, mv -T, dir fsync). Any failure aborts the run.
switch_to() {
	rm -f -- "$APP_ROOT/current.tmp" || die 1 "cannot remove current.tmp"
	ln -s -- "$RELEASES_DIR/$1" "$APP_ROOT/current.tmp" || die 1 "cannot create current.tmp"
	fault switch:linked || die 1 "fault switch:linked"
	mv -T -- "$APP_ROOT/current.tmp" "$APP_ROOT/current" || die 1 "cannot switch current"
	fault switch:swapped || die 1 "fault switch:swapped"
	sync -- "$APP_ROOT" || die 1 "cannot sync $APP_ROOT"
	fault switch:synced || die 1 "fault switch:synced"
}

# True once <url> answers like <expect> (2xx: 200-299; any: any HTTP status) within HEALTH_TIMEOUT, every 2s.
# Needs curl exit 0 and a 3-digit code; ~/.curlrc (-q) and proxy settings (--noproxy) can't redirect the check.
health_ok() {
	local url=$1 expect=$2 deadline wait code rc
	deadline=$(($(date +%s) + HEALTH_TIMEOUT))
	while :; do
		wait=$((deadline - $(date +%s)))
		((wait >= 1)) || wait=1
		((wait <= 5)) || wait=5
		rc=0
		code=$(curl -q -s -o /dev/null --noproxy '*' -w '%{http_code}' -m "$wait" "$url") || rc=$?
		if ((rc == 0)) && [[ "$code" =~ ^[0-9]{3}$ && "$code" != 000 ]]; then
			if [[ "$expect" == any ]] || ((10#$code >= 200 && 10#$code <= 299)); then return 0; fi
		fi
		(($(date +%s) + 2 <= deadline)) || return 1
		sleep 2
	done
}

# Restart unit #<i> onto release <id>: pin the intent, restart, health-check, then collapse the pin to <id>.
# Status: 0 ok, 1 failed (FAIL_REASON set), 2 pin overflow.
restart_unit() {
	local i=$1 id=$2 unit=${UNITS[$1]} rc=0
	pin_unit "$unit" "$id" || return 2
	fault "restart:$unit" || die 1 "fault restart:$unit"
	timeout -k 10 90 sudo -n systemctl restart "$unit" || rc=$?
	fault "restarted:$unit" || die 1 "fault restarted:$unit"
	if ((rc != 0)); then
		FAIL_REASON="restart of $unit failed (rc $rc)"
		return 1
	fi
	if ! health_ok "${URLS[$i]}" "${EXPECTS[$i]}"; then
		FAIL_REASON="health check of $unit failed"
		return 1
	fi
	write_state "unit.$unit" "$id" || die 1 "cannot write state/unit.$unit"
}

# A deploy restart failed: hold on a first deploy or after a successful post_switch; otherwise roll back.
deploy_failed() {
	local failed=$1 rc=$2
	((rc != 2)) || hold_deploy "$failed" "unit has too many unresolved releases; resolve state/unit files, then --resume"
	[[ -n "$OLD_ID" ]] || hold_deploy "$failed" "first deploy of $NEW_ID failed: $FAIL_REASON"
	[[ "$JOURNAL_HOOK" == no ]] || hold_deploy "$failed" "deploy of $NEW_ID failed after post_switch: $FAIL_REASON"
	rollback_deploy "$FAIL_REASON"
}

# Pin <id> for every unit, switch current to it, restart and health-check every unit onto it; hold on failure.
restore_release() {
	local id=$1 i rc
	pin_all "$id" || hold_deploy rolling-back "unit $OVERFLOW_UNIT has too many unresolved releases"
	switch_to "$id"
	for i in "${!UNITS[@]}"; do
		rc=0
		restart_unit "$i" "$id" || rc=$?
		((rc == 0)) || hold_deploy "rolling-back:${UNITS[$i]}" "rollback to $id failed: $FAIL_REASON"
	done
}

# Automatic rollback (op=deploy phase=rolling-back): back to OLD_ID, restart and health-check every unit, then
# record NEW as rejected. Failure → held with the link left where it is. Exits 1.
rollback_deploy() {
	local why=$1
	journal rolling-back
	release_sha "$OLD_ID" || hold_deploy rolling-back "old release $OLD_ID is unusable; $why"
	restore_release "$OLD_ID"
	write_state rejected "$NEW_SHA" || die 1 "cannot write state/rejected"
	journal "done"
	record_result rolled-back "$NEW_ID"
	alert WARN "rolled back ${NEW_SHA:0:12} ($NEW_ID) to $OLD_ID: $why"
	exit 1
}

# Delete releases (and their refs/deployed/<id>) beyond KEEP_RELEASES, keeping deployed, last_good, previous and
# every id named in any state/unit.* file. Fail closed: an invalid protecting file skips the prune.
# ponytail: "newest" is wall-clock id order; a clock jump can misorder, a sequence counter would fix it.
prune() {
	local -A keep=()
	local name file id ref rc ids=() j
	for name in deployed last_good previous; do
		rc=0
		read_state "$name" "$ID_RE" || rc=$?
		case "$rc" in
		0) keep[$STATE_VALUE]=1 ;;
		1) ;;
		*)
			log "WARN prune skipped: state/$name is invalid"
			return 0
			;;
		esac
	done
	for file in "$STATE_DIR"/unit.*; do
		if [[ ! -e "$file" || "$file" == *.tmp ]]; then continue; fi
		if ! read_state "${file##*/}" "$UNIT_STATE_RE"; then
			log "WARN prune skipped: ${file##*/} is invalid"
			return 0
		fi
		for id in $STATE_VALUE; do keep[$id]=1; done
	done
	mapfile -t ids < <(find "$RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' |
		grep -E "^$ID_RE$" | sort -t- -k2,2 -k3,3)
	for ((j = ${#ids[@]} - KEEP_RELEASES; j < ${#ids[@]}; j++)); do
		if ((j >= 0)); then keep[${ids[$j]}]=1; fi
	done
	for id in "${ids[@]}"; do
		[[ -z "${keep[$id]:-}" ]] || continue
		rm -rf -- "${RELEASES_DIR:?}/$id" || die 1 "prune: cannot remove $id"
		fault prune:dir || die 1 "fault prune:dir"
		git -C "$REPO_DIR" update-ref -d "refs/deployed/$id" || die 1 "prune: cannot delete refs/deployed/$id"
		fault prune:ref || die 1 "fault prune:ref"
	done
	while IFS= read -r ref; do
		id=${ref#refs/deployed/}
		if [[ -n "${keep[$id]:-}" || -d "$RELEASES_DIR/$id" ]]; then continue; fi
		git -C "$REPO_DIR" update-ref -d "$ref" || die 1 "prune: cannot delete $ref"
	done < <(git -C "$REPO_DIR" for-each-ref --format='%(refname)' refs/deployed/)
	sync -- "$RELEASES_DIR" || die 1 "prune: cannot sync the releases dir"
}

# Record NEW_ID as deployed in replay-safe order (ref, deployed, last_good, previous, rejected), prune, done.
commit_release() {
	journal committing
	git -C "$REPO_DIR" update-ref "refs/deployed/$NEW_ID" "$NEW_SHA" || die 1 "cannot write refs/deployed/$NEW_ID"
	fault commit:ref || die 1 "fault commit:ref"
	write_state deployed "$NEW_ID" || die 1 "cannot write state/deployed"
	write_state last_good "$NEW_ID" || die 1 "cannot write state/last_good"
	if [[ -n "$OLD_ID" ]]; then write_state previous "$OLD_ID" || die 1 "cannot write state/previous"; fi
	clear_state rejected || die 1 "cannot clear state/rejected"
	prune
	journal "done"
	record_result deployed "$NEW_ID"
	alert INFO "deployed $NEW_ID (${NEW_SHA:0:12})"
}

# Switch to the built release, run post_switch, restart units with health checks; roll back or hold on failure,
# commit on success (PLAN §8 steps 6-10).
deploy_release() {
	local i rc
	JOURNAL_HOOK=no
	pin_all "$NEW_ID" ||
		hold_deploy switching "unit $OVERFLOW_UNIT has too many unresolved releases; stop or retire it, fix state/unit.$OVERFLOW_UNIT, then --resume"
	journal switching
	switch_to "$NEW_ID"
	if declare -F post_switch >/dev/null; then
		journal importing
		run_step post_switch "$RELEASE_DIR" || hold_deploy importing "post_switch failed for $NEW_ID; link left on it"
		JOURNAL_HOOK=yes
		journal imported
	fi
	for i in "${!UNITS[@]}"; do
		journal "restarting:${UNITS[$i]}" "${UNITS[$i]}"
		rc=0
		restart_unit "$i" "$NEW_ID" || rc=$?
		((rc == 0)) || deploy_failed "restarting:${UNITS[$i]}" "$rc"
	done
	commit_release
}

# ---------- operator modes ----------

# True if <unit> is configured in SERVICES.
is_configured() {
	local unit
	for unit in "${UNITS[@]}"; do [[ "$unit" != "$1" ]] || return 0; done
	return 1
}

# WARN when state/db_imported names a commit that <sha> doesn't contain (<what> names it): the DB is never rolled back.
warn_db_newer() {
	read_state db_imported "$SHA_RE" || return 0
	git -C "$REPO_DIR" merge-base --is-ancestor "$STATE_VALUE" "$1" 2>/dev/null ||
		log "WARN the DB was imported at ${STATE_VALUE:0:12}, which $2 doesn't contain; the DB is not rolled back"
}

# --hold [reason...]: write HOLD (masked, sanitized). The journal is untouched, so an automatic held record stays.
hold_mode() {
	local reason
	reason=$(sanitize "${*:-held by operator}")
	write_state HOLD "$reason" || die 1 "cannot write HOLD"
	alert INFO "held by operator: $reason"
	stamp_hold
}

# --resume: refuse unless one release is consistently live (current, deployed and every configured unit pin agree),
# warn about stale unit files and a newer DB, then journal done, alert stamp and HOLD cleared, in that order.
resume_mode() {
	local unit file
	[[ -e "$STATE_DIR/HOLD" || -L "$STATE_DIR/HOLD" ]] || die 0 "not held"
	load_current
	require_live resume
	for file in "$STATE_DIR"/unit.*; do
		unit=${file##*/unit.}
		if [[ -e "$file" && "$file" != *.tmp ]] && ! is_configured "$unit"; then
			log "WARN state/unit.${unit//[^A-Za-z0-9@._-]/?} is stale (not in SERVICES): stop and disable it, then delete the file"
		fi
	done
	[[ -z "$DEPLOYED_ID" ]] || warn_db_newer "$CUR" "deployed $DEPLOYED_ID"
	write_state journal "op=deploy phase=done old=- new=- unit=- hook=no ts=$(date +%s)" || die 1 "cannot write the journal"
	clear_state alerted_hold_at || die 1 "cannot clear state/alerted_hold_at"
	clear_state HOLD || die 1 "cannot remove HOLD"
	log "resumed: deploys continue on the next run"
}

# Exit 1 ("<what> refused: ...") unless one release is consistently live: current points at releases/<deployed> (both
# absent when nothing was ever deployed) and every configured state/unit.<u> is absent or exactly <deployed>.
# Needs load_current first.
require_live() {
	local what=$1 unit rc target='' fix="make one release live with --rollback <id>, then --resume"
	if [[ -L "$APP_ROOT/current" ]]; then
		target=$(readlink -- "$APP_ROOT/current")
	elif [[ -e "$APP_ROOT/current" ]]; then
		target="$APP_ROOT/current (not a symlink)"
	fi
	[[ "$target" == "${DEPLOYED_ID:+$RELEASES_DIR/$DEPLOYED_ID}" ]] ||
		die 1 "$what refused: current is ${target:-absent} but deployed is ${DEPLOYED_ID:-absent}; $fix"
	for unit in "${UNITS[@]}"; do
		rc=0
		read_state "unit.$unit" "$UNIT_STATE_RE" || rc=$?
		if ((rc == 1)) || [[ "$rc" == 0 && -n "$DEPLOYED_ID" && "$STATE_VALUE" == "$DEPLOYED_ID" ]]; then continue; fi
		die 1 "$what refused: state/unit.$unit is not resolved to ${DEPLOYED_ID:-a deployed release}; $fix"
	done
}

# --redeploy with nothing new to deploy: restart every unit onto the deployed release (no build, no switch, no
# journal: current never moves and every pin already names only it). The first failure stops there (later units are
# untouched), records restart-failed and alerts CRIT; no HOLD and no rollback, since there is nothing to go back to.
restart_live() {
	local i rc
	[[ -n "$DEPLOYED_ID" ]] || die 1 "redeploy: nothing deployed yet; use --deploy or --force"
	require_live redeploy
	for i in "${!UNITS[@]}"; do
		rc=0
		restart_unit "$i" "$DEPLOYED_ID" || rc=$?
		((rc != 2)) || FAIL_REASON="unit ${UNITS[$i]} has too many unresolved releases"
		if ((rc != 0)); then
			record_result restart-failed "$DEPLOYED_ID"
			alert CRIT "restart of $DEPLOYED_ID failed: $FAIL_REASON"
			exit 1
		fi
	done
	record_result restarted "$DEPLOYED_ID"
	alert INFO "restarted $DEPLOYED_ID (nothing new to deploy)"
	exit 0
}

# Make release <target> live under HOLD (--rollback and its recovery): HOLD first, journal op=rollback, restore every
# unit, then ref, deployed, rejected=<from>'s sha (when <from> is a release with another sha) and journal done.
manual_rollback() {
	local target=$1 from=$2 sha
	release_sha "$target" || die 1 "release $target is missing or invalid"
	sha=$RELEASE_SHA
	write_state HOLD "manual rollback to $target" || die 1 "cannot write HOLD"
	JOURNAL_OP=rollback JOURNAL_HOOK=no OLD_ID=$target NEW_ID=$from
	journal rolling-back || die 1 "cannot write the journal"
	restore_release "$target"
	git -C "$REPO_DIR" update-ref "refs/deployed/$target" "$sha" ||
		log "WARN cannot write refs/deployed/$target (is the commit missing from repo.git?)"
	write_state deployed "$target" || die 1 "cannot write state/deployed"
	if [[ -n "$from" ]] && release_sha "$from" && [[ "$RELEASE_SHA" != "$sha" ]]; then
		write_state rejected "$RELEASE_SHA" || die 1 "cannot write state/rejected"
	fi
	journal "done" || die 1 "cannot write the journal"
	record_result manual-rollback "$target"
	warn_db_newer "$sha" "release $target"
	alert WARN "manual rollback to $target done; held until --resume"
}

# --rollback [id]: make <id> (default: state/previous) live; "from" is the release current points at, if any.
rollback_mode() {
	local target=${1:-} from=''
	if [[ -n "$target" ]]; then
		[[ "$target" =~ ^$ID_RE$ ]] || usage
	else
		read_state previous "$ID_RE" || die 1 "no previous release; give an id"
		target=$STATE_VALUE
	fi
	[[ ! -e "$APP_ROOT/current" || -L "$APP_ROOT/current" ]] ||
		die 1 "$APP_ROOT/current is not a symlink; refusing to roll back"
	if [[ -L "$APP_ROOT/current" ]]; then
		from=$(basename -- "$(readlink -- "$APP_ROOT/current")")
		[[ "$from" =~ ^$ID_RE$ ]] || from=''
	fi
	manual_rollback "$target" "$from"
}

# --import-db: forced DB hook run for the release current points at. HOLD goes first, so a crash mid-import stays
# held; it stays held either way, so the operator checks the app, then runs --resume.
import_db_mode() {
	local target='' id
	declare -F mysql_dump_import >/dev/null ||
		die 1 "--import-db: the conf does not source hooks/mysql-dump-import.sh (no mysql_dump_import function)"
	[[ ! -L "$APP_ROOT/current" ]] || target=$(readlink -- "$APP_ROOT/current")
	id=${target##*/}
	{ [[ "$target" == "$RELEASES_DIR/$id" && "$id" =~ ^$ID_RE$ ]] && release_sha "$id"; } ||
		die 1 "nothing to import: current is not a valid release"
	write_state HOLD "import-db of $id" || die 1 "cannot write HOLD"
	RELEASE_DIR="$RELEASES_DIR/$id" NEW_ID=$id NEW_SHA=$RELEASE_SHA OLD_ID='' OLD_SHA=''
	log "importing the DB from $id (${NEW_SHA:0:12})"
	if ! run_step mysql_dump_import "$RELEASE_DIR" --force; then
		write_state HOLD "import-db of $id failed, DB state unknown" || die 1 "cannot write HOLD"
		alert CRIT "import-db of $id failed, DB state unknown; held until --resume"
		stamp_hold
		exit 1
	fi
	alert INFO "DB imported from $id (${NEW_SHA:0:12}); held until --resume"
	stamp_hold
}

# --db-baseline <sha>: record state/db_imported without importing (after a manual DB restore). The commit must be
# in repo.git, since the hook diffs against it.
db_baseline_mode() {
	local sha
	sha=$(git -C "$REPO_DIR" rev-parse --verify --quiet "$1^{commit}") ||
		die 1 "commit $1 is not in repo.git (or is ambiguous); deploy once so it is fetched"
	write_state db_imported "$sha" || die 1 "cannot write state/db_imported"
	log "db_imported set to ${sha:0:12}"
}

# Print state/<name> for --status: its value, "-" when absent, "invalid" or "unreadable". Never exits.
status_value() {
	local value rc=0
	if [[ ! -e "$STATE_DIR/$1" && ! -L "$STATE_DIR/$1" ]]; then
		echo -
		return 0
	fi
	value=$(read_state "$1" "$2" "${3:-512}" 2>/dev/null && printf '%s' "$STATE_VALUE") || rc=$?
	case "$rc" in
	0) printf '%s\n' "$value" ;;
	2) echo invalid ;;
	*) echo unreadable ;;
	esac
}

# Print "(<n>s ago)" for epoch <t>, or "(in the future)".
age() {
	local now
	now=$(date +%s)
	if ((10#$1 <= now)); then echo "($((now - 10#$1))s ago)"; else echo "(in the future)"; fi
}

# --summary: one line in the SUMMARY_RE grammar, for vm-autodeploy list (which runs as root). Read-only like --status.
# Every value is validated state or a fixed word, never free text, and the line is checked before it is printed.
show_summary() {
	local held=no live=- word=- at=- ref=- last_poll=- value line
	if [[ -d "$STATE_DIR" ]]; then
		if [[ -e "$STATE_DIR/HOLD" || -L "$STATE_DIR/HOLD" ]]; then held=yes; fi
		live=$(status_value deployed "$ID_RE")
		last_poll=$(status_value last_poll '[0-9]{1,12}')
		value=$(status_value last_result "$LAST_RESULT_RE")
		case "$value" in
		- | invalid | unreadable) word=$value ;;
		*) read -r at word ref <<<"$value" ;;
		esac
	fi
	line="summary v1 enabled=$ENABLED held=$held live=$live result=$word result_at=$at result_ref=$ref last_poll=$last_poll"
	[[ "$line" =~ $SUMMARY_RE ]] || die 1 "internal error: summary does not match its grammar"
	printf '%s\n' "$line"
}

# --status: print state read-only; no lock, nothing created or cleaned, fields may be mid-deploy inconsistent.
show_status() {
	local name value file unit note n current=-
	if [[ ! -d "$STATE_DIR" ]]; then
		echo "$PROJECT: not initialized"
		return 0
	fi
	echo "$PROJECT (read without the lock; fields can be mid-deploy inconsistent)"
	echo "enabled: $ENABLED"
	if [[ -e "$STATE_DIR/HOLD" || -L "$STATE_DIR/HOLD" ]]; then echo "held: $(hold_reason)"; else echo "held: no"; fi
	echo "journal: $(status_value journal "$JOURNAL_RE" 1024)"
	if [[ -L "$APP_ROOT/current" ]]; then current=$(basename -- "$(readlink -- "$APP_ROOT/current")"); fi
	echo "current: ${current//[^A-Za-z0-9._-]/?}"
	value=$(status_value deployed "$ID_RE")
	if [[ "$value" =~ ^$ID_RE$ ]] && release_sha "$value"; then value+=" (${RELEASE_SHA:0:12})"; fi
	echo "deployed: $value"
	for name in last_good previous; do echo "$name: $(status_value "$name" "$ID_RE")"; done
	for name in rejected db_imported; do echo "$name: $(status_value "$name" "$SHA_RE")"; done
	value=$(status_value last_poll '[0-9]{1,12}')
	if [[ "$value" =~ ^[0-9]+$ ]]; then value+=" $(age "$value")"; fi
	echo "last_poll: $value"
	value=$(status_value last_result "$LAST_RESULT_RE")
	if [[ "$value" =~ ^([0-9]+)\  ]]; then value+=" $(age "${BASH_REMATCH[1]}")"; fi
	echo "last_result: $value"
	for file in "$STATE_DIR"/unit.*; do
		if [[ (! -e "$file" && ! -L "$file") || "$file" == *.tmp ]]; then continue; fi
		unit=${file##*/unit.}
		value=$(status_value "unit.$unit" "$UNIT_STATE_RE")
		note=''
		is_configured "$unit" || note+=' (stale: not in SERVICES)'
		n=$(wc -w <<<"$value")
		((n <= 1)) || note+=" (unresolved: $n candidates)"
		echo "unit ${unit//[^A-Za-z0-9@._-]/?}: $value$note"
	done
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
	case "$MODE" in
	--status)
		show_status
		exit 0
		;;
	--summary)
		show_summary
		exit 0
		;;
	esac
	mkdir -p "$RELEASES_DIR" "$STATE_DIR"
	chmod 750 "$STATE_DIR"
	take_lock
	[[ -d "$REPO_DIR" ]] || git init -q --bare "$REPO_DIR"
	reconcile
	case "$MODE" in
	--tick | --deploy | --redeploy | --force)
		check_hold
		[[ "$MODE" != --tick ]] || tick_gate
		fetch
		decide
		[[ ! -e "$APP_ROOT/current" || -L "$APP_ROOT/current" ]] ||
			die 1 "$APP_ROOT/current is not a symlink; refusing to deploy"
		build_release
		deploy_release
		;;
	--hold) hold_mode "${MODE_ARGS[@]}" ;;
	--resume) resume_mode ;;
	--rollback) rollback_mode "${MODE_ARGS[@]}" ;;
	--import-db) import_db_mode ;;
	--db-baseline) db_baseline_mode "${MODE_ARGS[@]}" ;;
	esac
}

main "$@"
