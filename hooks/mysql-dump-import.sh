# shellcheck shell=bash
# vm-autodeploy optional hook: import SQL dumps kept in the repo into MySQL. For staging. Spec: docs/PLAN.md §9.
# A project conf sources this file and calls `mysql_dump_import` from post_switch(). deploy.sh runs it as a step (own
# process group, timeout, masked output, cwd = the release) with APP_ROOT STATE_DIR RELEASE_DIR NEW_SHA set.
# `deploy.sh --import-db` calls it with --force. Conf keys (checked by deploy.sh at load): DB_DUMP_DIR DB_DUMP_FILES
# DB_BACKUP_SCHEMAS DB_CNF, optional DB_SED. DB_CNF is only ever passed to the mysql clients, never read here.

# Print a failure line; returns 1 so callers can write `check || _db_fail "msg" || return`.
_db_fail() {
	printf 'mysql_dump_import: %s\n' "$*"
	return 1
}

# Status 0 when the dumps changed since state/db_imported, 1 to skip (reason printed), 2 on error (printed).
_db_should_import() {
	local file="$STATE_DIR/db_imported" re=$'^([0-9a-f]{40})\n[.]$' content base rc=0
	if [[ ! -e "$file" && ! -L "$file" ]]; then
		echo "WARN baseline unknown: restore the DB, then --db-baseline <sha>, or run --import-db"
		return 1
	fi
	content=$(head -c 64 -- "$file" 2>/dev/null; echo .)
	[[ -f "$file" && ! -L "$file" && "$content" =~ $re ]] || _db_fail "state/db_imported is invalid" || return 2
	base=${BASH_REMATCH[1]}
	git -C "$APP_ROOT/repo.git" diff --quiet "$base" "$NEW_SHA" -- "$DB_DUMP_DIR" || rc=$?
	case "$rc" in
	0)
		echo "skip: no dump changes since ${base:0:12}"
		return 1
		;;
	1) return 0 ;;
	*) _db_fail "cannot diff the dumps against ${base:0:12} (rc $rc)" || return 2 ;;
	esac
}

# Refuse unless every DB_DUMP_FILES entry is a regular file resolving inside the release (no symlink escape).
_db_check_files() {
	local root files file real
	root=$(readlink -f -- "$RELEASE_DIR") || _db_fail "cannot resolve the release dir" || return
	read -ra files <<<"$DB_DUMP_FILES"
	for file in "${files[@]}"; do
		real=$(readlink -f -- "$RELEASE_DIR/$file") || real=''
		[[ "$real" == "$root"/* && -f "$real" ]] || _db_fail "dump $file is missing or resolves outside the release" || return
	done
}

# Back up DB_BACKUP_SCHEMAS (with routines and events) to shared/db-backups/<UTC ts>-<rand>.sql.gz (600), keeping it
# plus the 2 newest others. The file and dir are fsynced before returning, so no import starts without a durable
# backup. Refuses when free space is under twice the last backup's size.
_db_backup() {
	local dir="$APP_ROOT/shared/db-backups" schemas old=() last avail partial final i
	read -ra schemas <<<"$DB_BACKUP_SCHEMAS"
	{ mkdir -p -- "$dir" && chmod 700 -- "$dir" && rm -f -- "$dir"/.partial.*; } || _db_fail "cannot prepare $dir" || return
	mapfile -t old < <(compgen -G "$dir/*.sql.gz" | sort)
	if ((${#old[@]})); then
		last=$(stat -c %s -- "${old[-1]}") || last=0
		avail=$(df --output=avail -B1 -- "$dir" | tail -n 1) || avail=''
		avail=${avail//[[:space:]]/}
		[[ "$avail" =~ ^[0-9]+$ ]] && ((avail >= 2 * last)) ||
			_db_fail "not enough free space for a backup (needs twice the last backup, $last bytes)" || return
	fi
	partial=$(mktemp "$dir/.partial.XXXXXX") || _db_fail "cannot create a backup file" || return
	if ! mysqldump --defaults-extra-file="$DB_CNF" --single-transaction --no-tablespaces --routines --events --databases "${schemas[@]}" |
		gzip >"$partial"; then
		rm -f -- "$partial"
		_db_fail "backup failed (mysqldump or gzip)" || return
	fi
	sync -- "$partial" || _db_fail "cannot sync the backup file" || return
	final="$dir/$(date -u +%Y%m%dT%H%M%SZ)-${partial##*.}.sql.gz"
	mv -- "$partial" "$final" || _db_fail "cannot name the backup" || return
	sync -- "$dir" || _db_fail "cannot sync the backup dir" || return
	for ((i = 0; i < ${#old[@]} - 2; i++)); do rm -f -- "${old[$i]}"; done
	echo "backed up ${schemas[*]} to db-backups/${final##*/}"
}

# Import each DB_DUMP_FILES entry in order; with DB_SED, from a sandboxed sed copy (state/step.*, removed after).
_db_import_files() {
	local files file src tmp rc
	read -ra files <<<"$DB_DUMP_FILES"
	for file in "${files[@]}"; do
		src="$RELEASE_DIR/$file" tmp='' rc=0
		if [[ -n "${DB_SED:-}" ]]; then
			tmp=$(mktemp "$STATE_DIR/step.XXXXXX") || _db_fail "cannot create a temp file" || return
			sed --sandbox -e "$DB_SED" -- "$src" >"$tmp" || rc=$?
			src=$tmp
		fi
		((rc != 0)) || mysql --defaults-extra-file="$DB_CNF" <"$src" || rc=$?
		[[ -z "$tmp" ]] || rm -f -- "$tmp"
		((rc == 0)) || _db_fail "import of $file failed (rc $rc)" || return
	done
}

# Record NEW_SHA in state/db_imported atomically (tmp, fsync, rename, dir fsync).
_db_record() {
	local tmp="$STATE_DIR/db_imported.tmp"
	{ printf '%s\n' "$NEW_SHA" >"$tmp" && sync -- "$tmp" && mv -f -- "$tmp" "$STATE_DIR/db_imported" &&
		sync -- "$STATE_DIR"; } || _db_fail "cannot write state/db_imported"
}

# post_switch helper: when the dumps changed since state/db_imported (or with --force), back up, import every dump,
# then record NEW_SHA. Non-zero means the DB state is unknown: deploy.sh holds.
mysql_dump_import() {
	local - rc=0 files
	set -o pipefail
	if [[ "${1:-}" != --force ]]; then
		_db_should_import || rc=$?
		((rc != 1)) || return 0
		((rc == 0)) || return 1
	fi
	_db_check_files || return
	_db_backup || return
	_db_import_files || return
	_db_record || return
	read -ra files <<<"$DB_DUMP_FILES"
	echo "imported ${#files[@]} dump file(s) at ${NEW_SHA:0:12}"
}
