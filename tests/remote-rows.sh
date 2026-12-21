#!/usr/bin/env bash
# Tests for remote rows (claude-dash.sh) and the poller (claude-dash-poll.sh).
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1"; fail=1; }

export HOME="$T/home"; mkdir -p "$HOME/.claude/sessions"
# No tmux server at this socket: the real one's claude panes would show up as
# blocked rows, because the fake HOME has no session json for them.
unset TMUX; export TMUX_TMPDIR="$T/tmux"; mkdir -p "$TMUX_TMPDIR"
export CLAUDE_DASH_REMOTES="$T/remotes.tsv" CLAUDE_DASH_CACHE="$T/cache"
mkdir -p "$CLAUDE_DASH_CACHE"
printf '# comment\nr1\thost1\tlist-cmd\tattach-prog\n' > "$CLAUDE_DASH_REMOTES"
C="$CLAUDE_DASH_CACHE/remote-r1.tsv"
list() { "$ROOT/claude-dash.sh" --list status 2>&1; }

base=$(rm -f "$C"; list); [[ -z "$base" ]] && ok "no cache: no rows" || bad "no cache: no rows"

printf 'jobs\tr1_proj_a\t1700000000\t1700000100\t0\n' > "$C"
row=$(list | awk -F'\t' '$7=="REMOTE|r1|r1_proj_a"')
f() { printf '%s' "$row" | awk -F'\t' -v n="$1" '{print $n}'; }
[[ "$(f 3)" == r1_proj_a && "$(f 6)" == 3 && "$(f 7)" == "REMOTE|r1|r1_proj_a" ]] && ok "fresh row" || bad "fresh row"

touch -t "$(date -v-10M +%Y%m%d%H%M.%S 2>/dev/null || date -d '10 minutes ago' +%Y%m%d%H%M.%S)" "$C"
row=$(list | awk -F'\t' '$7=="REMOTE|r1|r1_proj_a"')
[[ "$(f 6)" == 5 && "$(f 5)" == *"stale 10m"* && "$(f 13)" == $'\033[2;37m'* ]] && ok "stale row dim with age" || bad "stale row dim with age"

printf 'jobs\tbad name\t1\t2\t0\njobs\tshort\t1\t2\njobs\t$(x)\t1\t2\t0\njobs\tgood\t1\tx\t0\njobs\tok_1\t1\t2\t0\n' > "$C"
n=$(list | awk -F'\t' '$7 ~ /^REMOTE/' | wc -l | tr -d ' ')
[[ "$n" == 1 ]] && ok "invalid cache lines dropped" || bad "invalid cache lines dropped ($n)"

rm -f "$C"; rm -f "$CLAUDE_DASH_REMOTES"
[[ -z "$(list)" ]] && ok "no remotes.tsv: same output as before (no rows)" || bad "no remotes.tsv"

# poller with a stubbed ssh
printf 'r1\thost1\tlist-cmd\tattach-prog\n' > "$CLAUDE_DASH_REMOTES"
mkdir -p "$T/bin"
cat > "$T/bin/ssh" <<'STUB'
#!/usr/bin/env bash
[[ -n "${STUB_FAIL:-}" ]] && exit 255
printf 'jobs\tr1_x\t1\t2\t0\njunk line\n'
STUB
chmod +x "$T/bin/ssh"
PATH="$T/bin:$PATH" bash "$ROOT/claude-dash-poll.sh"
[[ "$(cat "$C" 2>/dev/null)" == $'jobs\tr1_x\t1\t2\t0' ]] && ok "poller success writes filtered cache" || bad "poller success"
touch -t 202001010000 "$C"; before=$(stat -f %m "$C" 2>/dev/null || stat -c %Y "$C")
STUB_FAIL=1 PATH="$T/bin:$PATH" bash "$ROOT/claude-dash-poll.sh"
after=$(stat -f %m "$C" 2>/dev/null || stat -c %Y "$C")
[[ "$before" == "$after" && "$(cat "$C")" == $'jobs\tr1_x\t1\t2\t0' && ! -e "$C.tmp" ]] && ok "poller failure keeps old file and mtime" || bad "poller failure"

exit $fail
