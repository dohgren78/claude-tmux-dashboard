#!/usr/bin/env bash
# claude-dash-poll.sh — refresh the remote-session cache read by claude-dash.sh.
# One runner per line in remotes.tsv: name<TAB>ssh_host<TAB>list_command<TAB>attach_program.
# The list command prints label<TAB>name<TAB>created_epoch<TAB>activity_epoch<TAB>attached.
# The cache file is replaced only on success; on failure the last snapshot (and its
# mtime, which claude-dash.sh turns into the stale age) stays untouched.
set -euo pipefail

REMOTES_FILE="${CLAUDE_DASH_REMOTES:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-dash/remotes.tsv}"
CACHE="${CLAUDE_DASH_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/claude-dash}"
KILL_AFTER="${CLAUDE_DASH_POLL_KILL:-20}"

[[ -f "$REMOTES_FILE" ]] || exit 0
umask 077
mkdir -p "$CACHE" "$HOME/.ssh"
chmod 700 "$CACHE"

poll_one() {
  local name="$1" host="$2" cmd="$3" tmp="$CACHE/remote-$1.tsv.tmp.$$" pid killer rc=0   # $$: overlapping runs must not share a temp file
  ssh -o BatchMode=yes -o ConnectTimeout=4 -o ServerAliveInterval=5 -o ServerAliveCountMax=1 \
      -o ControlMaster=auto -o ControlPath="$HOME/.ssh/cm-dash-%C" -o ControlPersist=10m \
      "$host" "$cmd" > "$tmp.raw" 2>/dev/null &
  pid=$!
  ( trap 'kill "$s" 2>/dev/null; exit 0' TERM; sleep "$KILL_AFTER" & s=$!; wait "$s"; kill "$pid" 2>/dev/null ) &
  killer=$!
  wait "$pid" || rc=$?
  kill "$killer" 2>/dev/null || true
  wait "$killer" 2>/dev/null || true
  if (( rc != 0 )); then rm -f "$tmp" "$tmp.raw"; return 0; fi
  LC_ALL=C awk -F'\t' 'NF==5 && $1 ~ /^[A-Za-z0-9_.-]+$/ && $2 ~ /^[A-Za-z0-9_.-]{1,80}$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/' "$tmp.raw" > "$tmp" || true
  rm -f "$tmp.raw"
  mv -f "$tmp" "$CACHE/remote-$name.tsv"
}

pids=()
while IFS=$'\t' read -r name host cmd _attach || [[ -n "${name:-}" ]]; do
  [[ -z "$name" || "$name" == \#* ]] && continue
  [[ "$name" =~ ^[a-z0-9-]{1,20}$ && -n "$host" && -n "$cmd" ]] || continue
  poll_one "$name" "$host" "$cmd" &
  pids+=("$!")
done < "$REMOTES_FILE"
for p in "${pids[@]+"${pids[@]}"}"; do wait "$p" || true; done
