#!/usr/bin/env bash
# vm-autodeploy installer. Run as root from a checkout. Spec: docs/PLAN.md §4, §5, §11; operator steps: docs/SETUP.md.
#   install.sh tool                         install/upgrade /opt/vm-autodeploy, known_hosts, the systemd units
#   install.sh node <vX.Y.Z>                install Node to /opt/node/<ver>, sha256-checked against the installed pins
#   install.sh project <p> --app-root <dir> users deploy-<p>/svc-<p>, app dirs, deploy key, conf from the example,
#                                           RequiresMountsFor=<dir> drop-in for vm-autodeploy@<p>.service
# Exit: 0 ok, 1 failure, 64 usage. Idempotent: rerunning repairs or verifies, never overwrites keys or confs.
set -Eeuo pipefail
umask 022

PREFIX=
TRUSTED_UID=0
test_hook() { :; }
SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
OPT_DIR=$PREFIX/opt/vm-autodeploy
ETC_DIR=$PREFIX/etc/vm-autodeploy
UNIT_DIR=$PREFIX/etc/systemd/system
NODE_DIR=$PREFIX/opt/node
BIN_DIR=$PREFIX/usr/local/bin
TMP=

# Print <msg> to stderr and exit with <code>.
die() {
	printf 'install.sh: %s\n' "$2" >&2
	exit "$1"
}

# Print usage and exit 64.
usage() {
	echo "usage: install.sh tool | node <vX.Y.Z> | project <name> --app-root <abs dir>" >&2
	exit 64
}

# Refuse unless <path> and every ancestor up to / is a non-symlink owned by root or TRUSTED_UID, without g/o write.
check_trusted_path() {
	local path=$1 owner mode
	while :; do
		[[ ! -L "$path" ]] || die 1 "untrusted path: $path is a symlink"
		read -r owner mode < <(stat -c '%u %a' -- "$path") || die 1 "cannot stat $path"
		[[ "$owner" == 0 || "$owner" == "$TRUSTED_UID" ]] || die 1 "untrusted path: $path has owner uid $owner"
		(((8#$mode & 8#022) == 0)) || die 1 "untrusted path: $path is group/world-writable"
		[[ "$path" == / ]] && return 0
		path=$(dirname "$path")
	done
}

# Create root dir <dir> (755, with parents) only after its nearest existing ancestor passed the trust check.
make_root_dir() {
	local anc=$1
	while [[ ! -e "$anc" && ! -L "$anc" ]]; do anc=$(dirname "$anc"); done
	check_trusted_path "$anc"
	mkdir -p -- "$1" # umask 022: every created level is 755
	check_trusted_path "$1"
}

# Install <src> as <dst> with <mode> via a temp name and rename, so a running tick never sees a half-written file.
put_file() {
	local tmp
	tmp="$(dirname "$2")/.$(basename "$2").tmp"
	install -m "$3" -- "$1" "$tmp"
	mv -f -- "$tmp" "$2"
}

# Fail unless <path> is absent or a real dir (not a symlink).
real_dir_or_absent() {
	if [[ -L "$1" ]] || [[ -e "$1" && ! -d "$1" ]]; then die 1 "$1 is not a real dir (symlink or file)"; fi
}

# Print the nearest existing ancestor of <path> (the path itself if it exists).
existing_ancestor() {
	local anc=$1
	while [[ ! -e "$anc" && ! -L "$anc" ]]; do anc=$(dirname "$anc"); done
	printf '%s\n' "$anc"
}

# Install or upgrade the tool: scripts, hooks, pins, known_hosts, units, the vm-autodeploy command link; then reload
# systemd. The link path is checked before any change: absent → created, already our link → kept, else refused.
tool_cmd() {
	local hook unit cli="$OPT_DIR/vm-autodeploy" link="$BIN_DIR/vm-autodeploy"
	check_trusted_path "$(existing_ancestor "$BIN_DIR")"
	if [[ -L "$link" ]]; then
		[[ "$(readlink -- "$link")" == "$cli" ]] || die 1 "$link is a symlink to somewhere else; remove it, then rerun"
	elif [[ -e "$link" ]]; then
		die 1 "$link exists and is not our link; remove it, then rerun"
	fi
	make_root_dir "$OPT_DIR/hooks"
	make_root_dir "$ETC_DIR/keys"
	make_root_dir "$UNIT_DIR"
	put_file "$SRC/deploy.sh" "$OPT_DIR/deploy.sh" 755
	put_file "$SRC/vm-autodeploy" "$cli" 755
	for hook in "$SRC"/hooks/*.sh; do put_file "$hook" "$OPT_DIR/hooks/${hook##*/}" 644; done
	put_file "$SRC/node-versions.sha256" "$OPT_DIR/node-versions.sha256" 644
	put_file "$SRC/known_hosts" "$ETC_DIR/known_hosts" 644
	for unit in vm-autodeploy@.service vm-autodeploy@.timer; do put_file "$SRC/systemd/$unit" "$UNIT_DIR/$unit" 644; done
	make_root_dir "$BIN_DIR"
	[[ -L "$link" ]] || ln -s -- "$cli" "$link" # no -f: never follows or replaces anything
	systemctl daemon-reload
	echo "installed vm-autodeploy to $OPT_DIR (command: $link)"
}

# Download, verify and unpack Node <ver> to /opt/node/<ver>; the dir appears only after a full extraction.
node_cmd() {
	local ver=$1 arch name pins want='' sum file stage dest
	case "$(uname -m)" in
	x86_64) arch=x64 ;;
	aarch64) arch=arm64 ;;
	*) die 1 "unsupported architecture $(uname -m)" ;;
	esac
	name="node-$ver-linux-$arch.tar.gz"
	pins="$OPT_DIR/node-versions.sha256"
	[[ -f "$pins" ]] || die 1 "$pins is missing: run install.sh tool first"
	while read -r sum file; do [[ "$file" != "$name" ]] || want=$sum; done <"$pins"
	[[ "$want" =~ ^[0-9a-f]{64}$ ]] ||
		die 1 "$name is not pinned; add its checksum from https://nodejs.org/dist/$ver/SHASUMS256.txt to node-versions.sha256 and rerun install.sh tool"
	make_root_dir "$NODE_DIR"
	dest="$NODE_DIR/$ver"
	if [[ -d "$dest" ]]; then
		echo "node $ver already installed at $dest"
		return 0
	fi
	TMP=$(mktemp -d)
	trap 'rm -rf -- "$TMP"' EXIT
	curl -q -fsS --proto =https --tlsv1.2 -o "$TMP/$name" "https://nodejs.org/dist/$ver/$name" || die 1 "download of $name failed"
	sum=$(sha256sum -- "$TMP/$name") || die 1 "cannot checksum $name"
	sum=${sum%% *}
	[[ "$sum" == "$want" ]] || die 1 "checksum mismatch for $name: got $sum, pinned $want"
	stage="$NODE_DIR/.$ver.tmp"
	rm -rf -- "$stage"
	mkdir -m 755 -- "$stage"
	tar -xzf "$TMP/$name" --no-same-owner --strip-components=1 -C "$stage" || die 1 "cannot extract $name"
	mv -T -- "$stage" "$dest"
	echo "installed node $ver at $dest"
}

# Print the passwd fields "<uid> <home>" of <user>, or nothing when the user doesn't exist.
user_info() {
	local line uid home
	line=$(getent passwd "$1") || return 0
	IFS=: read -r _ _ uid _ _ home _ <<<"$line"
	printf '%s %s\n' "$uid" "$home"
}

# Refuse existing deploy/svc users that would break isolation (uid 0, shared uid, deploy home elsewhere).
check_users() {
	local deploy_user=$1 svc_user=$2 home=$3 d_uid d_home s_uid
	read -r d_uid d_home < <(user_info "$deploy_user") || true
	read -r s_uid _ < <(user_info "$svc_user") || true
	[[ "${d_uid:-}" != 0 ]] || die 1 "$deploy_user exists with uid 0"
	[[ "${s_uid:-}" != 0 ]] || die 1 "$svc_user exists with uid 0"
	[[ -z "${d_uid:-}" || "$d_uid" != "${s_uid:-}" ]] || die 1 "$deploy_user and $svc_user have the same uid $d_uid"
	[[ -z "${d_home:-}" || "$d_home" == "$home" ]] || die 1 "$deploy_user exists with home $d_home; app root mismatch"
}

# Create <user> (system, own group, nologin, no home dir created) with <home> unless it exists.
add_user() {
	[[ -z "$(user_info "$1")" ]] || return 0
	useradd --system --user-group --shell /usr/sbin/nologin --home-dir "$2" --no-create-home "$1"
}

# Set up subdir <path> as <owner> <mode>: create if missing; re-apply while the app root is root-owned
# (<repair>=yes: nobody else can touch it); otherwise only verify, printing the fix on mismatch.
app_subdir() {
	local path=$1 owner=$2 mode=$3 repair=$4 want uid cur
	if [[ ! -e "$path" ]]; then
		mkdir -m "$mode" -- "$path"
		[[ "$owner" == root ]] && return 0
		test_hook "chown:${path##*/}"
		chown -h "$owner:$owner" -- "$path"
	elif [[ "$repair" == yes ]]; then
		test_hook "chown:${path##*/}"
		chown -h "$owner:$owner" -- "$path"
		chmod "$mode" -- "$path"
	else
		read -r uid cur < <(stat -c '%u %a' -- "$path")
		if [[ "$owner" == root ]]; then
			want="0|$TRUSTED_UID"
		else
			want=$(user_info "$owner")
			want=${want%% *}
		fi
		[[ "$uid" =~ ^($want)$ && "$cur" == "$mode" ]] ||
			die 1 "$path has owner uid $uid mode $cur; fix with: chown -h $owner:$owner $path && chmod $mode $path"
	fi
}

# Create the deploy key once; print the public key for the repo's read-only deploy keys.
make_key() {
	local key=$1 user=$2 p=$3
	if [[ ! -e "$key" && ! -L "$key" ]]; then
		ssh-keygen -q -t ed25519 -N '' -C "vm-autodeploy-$p" -f "$key"
		chmod 600 -- "$key"
		chmod 644 -- "$key.pub"
		chown -h "$user:$user" -- "$key"
	fi
	echo "Add this as a read-only deploy key on the repo (GitHub: Settings > Deploy keys):"
	cat -- "$key.pub"
}

# Create the conf from the single-build example (APP_ROOT set) once; root:<deploy user> 640.
make_conf() {
	local conf=$1 user=$2 app=$3 tmp
	[[ ! -e "$conf" && ! -L "$conf" ]] || return 0
	tmp="$(dirname "$conf")/.$(basename "$conf").tmp"
	sed "s|^APP_ROOT=.*|APP_ROOT=$app|" "$SRC/examples/single-build.conf" >"$tmp"
	chmod 640 -- "$tmp"
	chown -h "root:$user" -- "$tmp"
	mv -f -- "$tmp" "$conf"
	echo "created $conf from examples/single-build.conf: edit it before the first deploy"
}

# Make vm-autodeploy@<p> wait for the mount holding <app> (a no-op on the root fs). Written every run, not only when
# <app> looks like a separate mount: if the data disk isn't mounted yet, detection would see / and skip it.
make_mount_dropin() {
	local p=$1 app=$2 dir="$UNIT_DIR/vm-autodeploy@$1.service.d" tmp
	make_root_dir "$dir"
	tmp="$dir/.app-root.conf.tmp"
	printf '[Unit]\nRequiresMountsFor=%s\n' "$app" >"$tmp"
	chmod 644 -- "$tmp"
	mv -f -- "$tmp" "$dir/app-root.conf"
	systemctl daemon-reload
}

# Print what the operator still does by hand (each needs a human decision).
print_next_steps() {
	local p=$1 app=$2 user="deploy-$1"
	cat <<EOF

Next steps for $p:
  1. Edit $ETC_DIR/$p.conf (REPO, BRANCH, NODE_BIN, SERVICES, ...).
  2. Allow the restarts: visudo -f /etc/sudoers.d/vm-autodeploy-$p, one exact entry per SERVICES unit, no wildcards:
       $user ALL=(root) NOPASSWD: /usr/bin/systemctl restart <unit-1>, /usr/bin/systemctl restart <unit-2>
  3. Static link for your units: ln -s $app/current /srv/apps/$p
  4. Create SHARED_PATHS under $app/shared with the owners the app needs (runtime-writable: svc-$p).
  5. First deploy: sudo -u $user /opt/vm-autodeploy/deploy.sh $p --deploy
  6. Then enable polling: systemctl enable --now vm-autodeploy@$p.timer
EOF
}

# Add project <p> with app root <app>: users, dirs, deploy key, conf. Trust and user checks run before any change.
project_cmd() {
	local p=$1 app=$2 user="deploy-$1" svc="svc-$1" uid repair=no name
	check_users "$user" "$svc" "$app/home"
	make_root_dir "$(dirname "$app")"
	real_dir_or_absent "$app"
	[[ -d "$app" ]] || mkdir -m 755 -- "$app"
	chmod 755 -- "$app"
	test_hook check:subdirs
	for name in releases state home shared shared/db-backups; do real_dir_or_absent "$app/$name"; done
	add_user "$user" "$app/home"
	add_user "$svc" /nonexistent
	check_users "$user" "$svc" "$app/home"
	read -r uid _ < <(stat -c '%u %a' -- "$app")
	[[ "$uid" != 0 && "$uid" != "$TRUSTED_UID" ]] || repair=yes
	app_subdir "$app/releases" "$user" 755 "$repair"
	app_subdir "$app/state" "$user" 750 "$repair"
	app_subdir "$app/home" "$user" 700 "$repair"
	app_subdir "$app/shared" root 755 "$repair"
	# DB hook backups. Created only while the app root is root-owned: later, its owner could swap shared/ for a symlink
	# between our check and mkdir. The printed command keeps that race, so it is for a project with no deploy running.
	[[ "$repair" == yes || -e "$app/shared/db-backups" ]] ||
		die 1 "$app/shared/db-backups is missing; with no deploy running (timer disabled), create it with: install -d -o $user -g $user -m 700 $app/shared/db-backups"
	app_subdir "$app/shared/db-backups" "$user" 700 "$repair"
	chown -h "$user:$user" -- "$app"
	make_root_dir "$ETC_DIR/keys"
	make_key "$ETC_DIR/keys/$p" "$user" "$p"
	make_conf "$ETC_DIR/$p.conf" "$user" "$app"
	make_mount_dropin "$p" "$app"
	print_next_steps "$p" "$app"
}

# Succeed when <dir> is an absolute path of [A-Za-z0-9._-] components, none of them . or .. (safe unquoted).
valid_app_root() {
	local part parts
	[[ "$1" =~ ^(/[A-Za-z0-9._-]+)+$ ]] || return 1
	IFS=/ read -ra parts <<<"${1#/}"
	for part in "${parts[@]}"; do [[ "$part" != . && "$part" != .. ]] || return 1; done
}

# Refuse unless running as root.
need_root() { [[ "$(id -u)" == 0 ]] || die 1 "must run as root"; }

# Parse the command line, check root, dispatch.
main() {
	case "${1:-}" in
	tool)
		(($# == 1)) || usage
		need_root
		tool_cmd
		;;
	node)
		{ (($# == 2)) && [[ "$2" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; } || usage
		need_root
		node_cmd "$2"
		;;
	project)
		{ (($# == 4)) && [[ "$3" == --app-root && "$2" =~ ^[a-z0-9-]{1,25}$ ]] && valid_app_root "$4"; } || usage
		need_root
		project_cmd "$2" "$4"
		;;
	*) usage ;;
	esac
}

main "$@"
