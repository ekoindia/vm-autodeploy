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
JOURNAL_RE="op=(deploy|rollback) phase=[a-z-]+(:[A-Za-z0-9@._-]+)? old=(-|$ID_RE) new=(-|$ID_RE) unit=(-|[A-Za-z0-9@._-]+) ts=[0-9]{1,12}"
JOURNAL_OP=deploy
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
	die 64 "usage: deploy.sh <project> [--tick|--deploy|--force|--rollback [id]|--hold [reason...]|--resume|--import-db|--db-baseline <sha>|--status]"
}

# Fault-injection point; a no-op in the installed tool. Tests target "<id>" (every occurrence) or "<id>#<n>".
fault() {
	FAULT_COUNTS[$1]=$((${FAULT_COUNTS[$1]:-0} + 1))
	test_hook "$1" && test_hook "$1#${FAULT_COUNTS[$1]}"
}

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
	[[ -f "$file" && ! -L "$file" && -r "$file" ]] || return 1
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
	[[ -d "$RELEASES_DIR/$id" && ! -L "$RELEASES_DIR/$id" ]] || return 1
	read_lines "$RELEASES_DIR/$id/.release" 3 || return 1
	[[ "${LINES[0]}" =~ ^sha=($SHA_RE)$ ]] || return 1
	RELEASE_SHA=${BASH_REMATCH[1]}
	[[ "${LINES[1]}" == "id=$id" && "${LINES[2]}" =~ ^built_at=[0-9]{8}T[0-9]{6}Z$ &&
		"${id:0:12}" == "${RELEASE_SHA:0:12}" ]]
}

# Write the journal record for <phase> from JOURNAL_OP, OLD_ID, NEW_ID and an optional <unit> (PLAN §7).
journal() {
	write_state journal "op=$JOURNAL_OP phase=$1 old=${OLD_ID:--} new=${NEW_ID:--} unit=${2:--} ts=$(date +%s)"
}

# Log an alert and send it to journald via logger (webhook: phase g). LEVEL is INFO, WARN or CRIT.
alert() {
	local level=$1 prio=crit line
	shift
	case "$level" in
	INFO) prio=info ;;
	WARN) prio=warning ;;
	esac
	line="[$level] ${HOSTNAME:-unknown} $PROJECT: $*"
	log "$line"
	logger -t vm-autodeploy -p "user.$prio" -- "$line" 2>/dev/null || true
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

# ---------- reconcile ----------

# Start of every locking run: drop leftover raw step logs, then recover an interrupted operation (PLAN §7).
reconcile() {
	local rc=0 op phase old new
	rm -f -- "$STATE_DIR"/step.* "$STATE_DIR"/mask.* || die 1 "cannot remove leftover step logs"
	read_state journal "$JOURNAL_RE" || rc=$?
	((rc != 1)) || return 0
	((rc == 0)) || die 1 "corrupt state: journal is invalid"
	read -r op phase old new _ <<<"$STATE_VALUE"
	op=${op#op=} phase=${phase#phase=} old=${old#old=} new=${new#new=}
	case "$op/$phase" in
	*/done) ;;
	deploy/building) recover_building "$old" "$new" ;;
	*) die 1 "corrupt state: journal phase $op/$phase is not handled" ;;
	esac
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
	JOURNAL_OP=deploy OLD_ID=$old NEW_ID=$new
	journal "done"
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

# Run conf function <fn> in <dir> as its own timed process group (setsid: $! is the group id), reap whatever it
# left behind, then print its output masked. Returns the step's status.
run_step() {
	local fn=$1 dir=$2 raw masked pid rc=0
	raw=$(mktemp "$STATE_DIR/step.XXXXXX") || return 1
	export PROJECT APP_ROOT STATE_DIR RELEASE_DIR NEW_SHA NEW_ID OLD_SHA OLD_ID
	# shellcheck disable=SC2016 # $1..$3 expand in the child shell
	PATH="$NODE_BIN:$PATH" setsid timeout -k 10 "$STEP_TIMEOUT" bash -c 'set -Eeo pipefail
		source "$1"
		cd "$2"
		declare -F build >/dev/null || build() { npm ci && npm run build --if-present; }
		"$3"' _ "$CONF" "$dir" "$fn" >"$raw" 2>&1 </dev/null &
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
	alert_throttled build WARN "build of ${NEW:0:12} failed: $1"
	exit 1
}

# Mark NEW rejected and stop: it holds something git archive can't carry. No HOLD; a fixed commit deploys.
refuse_commit() {
	rm -rf -- "$RELEASES_DIR/.staging-$NEW_ID" || die 1 "cannot remove the staging dir"
	write_state rejected "$NEW" || die 1 "cannot record the rejected sha"
	journal "done" || die 1 "cannot write the journal"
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
	reconcile
	case "$MODE" in
	--tick | --deploy | --force)
		check_hold
		[[ "$MODE" != --tick ]] || tick_gate
		fetch
		decide
		build_release
		journal "done"
		die 1 "switch not implemented yet"
		;;
	*) die 1 "$MODE: not implemented yet" ;;
	esac
}

main "$@"
