#!/usr/bin/env bash
# Tests for the rows and notes that show a wrong restore: blocked panes, the
# "older chat" check, last activity from the transcript, the version note and
# the restore-map age in the header.
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
T=$(mktemp -d)
PIDS=""
cleanup() {
  [[ -n "$PIDS" ]] && kill $PIDS 2>/dev/null
  # Only ever the private server under $T, never the user's own.
  [[ -S "$T/tmux/tmux-$(id -u)/default" ]] && tmux -S "$T/tmux/tmux-$(id -u)/default" kill-server 2>/dev/null
  rm -rf "$T"
}
trap cleanup EXIT
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1"; fail=1; }

export HOME="$T/home"
export CLAUDE_DASH_CACHE="$T/cache" CLAUDE_DASH_REMOTES="$T/no-remotes.tsv" CLAUDE_DASH_REGISTRY="$T/no-registry.tsv"
export CLAUDE_DASH_SNAPSHOT="$T/map.tsv" CLAUDE_DASH_CLAUDE="$T/bin/claude"
unset TMUX; export TMUX_TMPDIR="$T/tmux"
mkdir -p "$HOME/.claude/sessions" "$T/cache" "$T/tmux" "$T/bin" "$T/versions"
: > "$T/versions/9.9.9"; ln -s "$T/versions/9.9.9" "$T/bin/claude"

A=aaaaaaaa-0000-4000-8000-000000000001
B=bbbbbbbb-0000-4000-8000-000000000002
epoch() { date -j -u -f '%Y-%m-%dT%H:%M:%S' "$1" +%s 2>/dev/null || date -u -d "${1}Z" +%s; }
STARTED=$(( $(epoch 2026-01-03T00:00:00) * 1000 ))

# conv <project> <sid> <iso> [entrypoint]: a transcript with one reply at that time.
conv() {
  local d="$HOME/.claude/projects/${1//\//-}"
  mkdir -p "$d" "$1"
  printf '{"type":"assistant","entrypoint":"%s","timestamp":"%s.000Z","message":{"model":"claude-opus-5-5","usage":{"input_tokens":1000}}}\n' \
    "${4:-cli}" "$3" >> "$d/$2.jsonl"
}
# session <project> <sid> [version]: a live session json; its pid lands in SPID.
# Not called in $(...): the background sleep would hold the pipe open.
session() {
  sleep 300 >/dev/null 2>&1 & local pid=$!
  disown "$pid" 2>/dev/null   # no "Terminated" job noise at cleanup
  PIDS="$PIDS $pid"; SPID=$pid
  printf '{"pid":%s,"sessionId":"%s","cwd":"%s","status":"idle","startedAt":%s,"version":"%s","updatedAt":0}\n' \
    "$pid" "$2" "$1" "$STARTED" "${3:-9.9.9}" > "$HOME/.claude/sessions/$pid.json"
}
list() { "$ROOT/claude-dash.sh" --list status 2>&1; }
row()  { list | awk -F'\t' -v c="$1" '$10==c'; }
f()    { printf '%s' "$2" | awk -F'\t' -v n="$1" '{print $n}'; }

# 1. A newer interactive conversation of the same project -> older chat.
P1="$T/p1"; conv "$P1" "$A" 2026-01-01T10:00:00; conv "$P1" "$B" 2026-01-02T10:00:00
session "$P1" "$A"
r=$(row "$P1")
[[ "$(f 14 "$r")" == "STALE|$B|$(epoch 2026-01-02T10:00:00)" && "$(f 13 "$r")" == *"older chat"* ]] && ok "newer conversation: older chat" || bad "newer conversation: older chat"
[[ "$("$ROOT/claude-dash.sh" --preview "$r")" == *"Newest:     no"*"${B:0:8}"* ]] && ok "preview names the newer conversation" || bad "preview names the newer conversation"

# 2. Last activity is the last reply, not the file's mtime (which is now).
[[ "$(f 12 "$r")" == "$(epoch 2026-01-01T10:00:00)" ]] && ok "last activity from the transcript" || bad "last activity from the transcript"

# 3. A headless run (claude -p) is not a newer conversation; the verdict is cached.
P2="$T/p2"; conv "$P2" "$A" 2026-01-01T10:00:00; conv "$P2" "$B" 2026-01-02T10:00:00 sdk-cli
session "$P2" "$A"; pid2=$SPID
r=$(row "$P2")
[[ "$(f 14 "$r")" == OK && "$(f 13 "$r")" != *"older chat"* && -e "$T/cache/fresh/$pid2.$A.$STARTED" ]] && ok "headless run ignored, verdict cached" || bad "headless run ignored, verdict cached"

# 4. A conversation that is live in another session is not "the newer one".
P3="$T/p3"; conv "$P3" "$A" 2026-01-01T10:00:00; conv "$P3" "$B" 2026-01-02T10:00:00
session "$P3" "$A"; session "$P3" "$B"
n=$(row "$P3" | awk -F'\t' '$14=="OK"' | wc -l | tr -d ' ')
[[ "$n" == 2 ]] && ok "live elsewhere ignored" || bad "live elsewhere ignored"

# 5. Parked with x, or left with L: not "the newer one".
P4="$T/p4"; conv "$P4" "$A" 2026-01-01T10:00:00; conv "$P4" "$B" 2026-01-02T10:00:00
printf '%s\tparked\t%s\n' "$B" "$P4" > "$HOME/.claude/.claude-dash-slept"
session "$P4" "$A"
[[ "$(f 14 "$(row "$P4" | awk -F'\t' '$6!=5')")" == OK ]] && ok "parked conversation ignored" || bad "parked conversation ignored"
rm -f "$HOME/.claude/.claude-dash-slept"
P5="$T/p5"; conv "$P5" "$A" 2026-01-01T10:00:00; conv "$P5" "$B" 2026-01-02T10:00:00
printf '%s\n' "$B" > "$T/cache/fresh/left-behind"
session "$P5" "$A"
[[ "$(f 14 "$(row "$P5")")" == OK ]] && ok "left-behind conversation ignored" || bad "left-behind conversation ignored"
rm -f "$T/cache/fresh/left-behind"

# 6. A conversation that began in this session is never older.
P6="$T/p6"; conv "$P6" "$A" 2026-01-04T10:00:00; conv "$P6" "$B" 2026-01-02T10:00:00
session "$P6" "$A"
[[ "$(f 14 "$(row "$P6")")" == OK ]] && ok "conversation begun in this session" || bad "conversation begun in this session"

# 7. Version note only for a session on another build than the installed one.
P7="$T/p7"; conv "$P7" "$A" 2026-01-01T10:00:00
session "$P7" "$A" 1.2.3
[[ "$(f 13 "$(row "$P7")")" == *"v1.2.3"* && "$(f 13 "$(row "$P2")")" != *"v9.9.9"* ]] && ok "version note" || bad "version note"

# 8. A verdict whose session is gone is dropped.
kill "$pid2" 2>/dev/null; sleep 0.3
list >/dev/null
[[ ! -e "$T/cache/fresh/$pid2.$A.$STARTED" ]] && ok "verdict of a dead session dropped" || bad "verdict of a dead session dropped"

# 9. Header: age of the restore map.
h=$("$ROOT/claude-dash.sh" --print-header)
[[ "$h" != *"restore map"* ]] && ok "no restore map: nothing shown" || bad "no restore map: nothing shown"
: > "$T/map.tsv"
h=$(CLAUDE_DASH_COLS=300 "$ROOT/claude-dash.sh" --print-header)
[[ "$h" == *"restore map saved"*"ago"* ]] && ok "fresh restore map" || bad "fresh restore map"
touch -t "$(date -v-3H +%Y%m%d%H%M.%S 2>/dev/null || date -d '3 hours ago' +%Y%m%d%H%M.%S)" "$T/map.tsv"
h=$(CLAUDE_DASH_COLS=300 "$ROOT/claude-dash.sh" --print-header)
[[ "$h" == *"restore map 3h old"* ]] && ok "stale restore map" || bad "stale restore map"

# 10. Blocked row: a pane that runs claude with no session json. Needs tmux and
# a runnable copy of sleep named claude (tmux reports the executable's name).
# macOS kills a copied system binary until it is signed again.
mkdir -p "$T/fake"; cp /bin/sleep "$T/fake/claude" 2>/dev/null
codesign --force -s - "$T/fake/claude" >/dev/null 2>&1 || true
if command -v tmux >/dev/null 2>&1 && ( "$T/fake/claude" 0 ) 2>/dev/null; then
  tmux new-session -d -s blk -c "$P1" "printf 'Trust this folder?\n'; exec '$T/fake/claude' 300"
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [[ "$(tmux list-panes -t blk -F '#{pane_current_command}' 2>/dev/null)" == claude ]] && break; sleep 0.3
  done
  r=$(list | awk -F'\t' '$14=="BLOCKED"')
  [[ "$(f 6 "$r")" == -1 && "$(f 5 "$r")" == "trust prompt" && "$(f 7 "$r")" == "blk|"* && "$(f 10 "$r")" == *"/p1" ]] && ok "blocked row" || bad "blocked row"
  [[ "$(list | head -1 | awk -F'\t' '{print $14}')" == BLOCKED ]] && ok "blocked row sorts first" || bad "blocked row sorts first"
  pv=$("$ROOT/claude-dash.sh" --preview "$r")
  [[ "$pv" == *"blocked: trust prompt"*"Trust this folder?"* ]] && ok "blocked preview shows the pane" || bad "blocked preview shows the pane"
  # x refuses the session the dashboard runs in; with no client attached tmux
  # reports the most recent one, so make that another session.
  tmux new-session -d -s other "sleep 60"
  k=$("$ROOT/claude-dash.sh" --kill "$r")
  [[ "$k" == *"closed: blk"* ]] && ! tmux has-session -t blk 2>/dev/null && ok "x closes a blocked row" || bad "x closes a blocked row ($k)"
else
  echo "SKIP blocked row (no tmux, or the copied sleep does not run)"
fi

exit $fail
