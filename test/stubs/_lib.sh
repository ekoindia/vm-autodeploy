# shellcheck shell=bash
# Shared stub helpers, sourced by every stub: argv logging and scripted per-call outcomes.
set -u
: "${STUB_STATE:?stubs need STUB_STATE}" "${STUB_LOG:?stubs need STUB_LOG}"
STUB_NAME=$(basename "$0")

# Append this call's argv as one line to the stub log.
log_call() { printf '%s\n' "$STUB_NAME${*:+ $*}" >>"$STUB_LOG"; }

# Pop and print the next scripted outcome from $STUB_STATE/<name>.seq; return 1 when none is left.
next_seq() {
	local file="$STUB_STATE/$1.seq" first
	[[ -s "$file" ]] || return 1
	first=$(head -n 1 "$file")
	sed -i 1d "$file"
	printf '%s\n' "$first"
}
