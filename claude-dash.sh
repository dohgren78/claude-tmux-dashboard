#!/usr/bin/env bash
# claude-dash.sh — Read-only Claude Code session dashboard
# Opens an fzf popup listing every live Claude session with status, context %, and jump.
# Read-only against all session state. Only mutation: tmux jump on Enter (select+switch-client).
# See PLAN for hard constraints on what this script must not touch.
set -euo pipefail

SESSIONS_DIR="$HOME/.claude/sessions"
PROJECTS_DIR="$HOME/.claude/projects"
NAMES_FILE="$HOME/.claude/.claude-dash-slept"   # sessionId<TAB>tmux-name<TAB>cwd, written on sleep
NAMES_LOCK="${NAMES_FILE}.lock"                 # mkdir lock serialising x (append) and X (rewrite)
# Project registry for the n bind: name<TAB>absolute-path per line, such as the
# one a `cproj` helper keeps. Override with CLAUDE_DASH_REGISTRY.
REGISTRY_FILE="${CLAUDE_DASH_REGISTRY:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-project/projects.tsv}"
# Optional cproj helper. tmux popups run with a bare PATH (no ~/bin), so also
# look in the usual user bin dirs; CLAUDE_DASH_CPROJ overrides.
CPROJ="${CLAUDE_DASH_CPROJ:-$(command -v cproj 2>/dev/null || true)}"
if [[ -z "$CPROJ" ]]; then
  for _c in "$HOME/bin/cproj" "$HOME/.local/bin/cproj"; do
    if [[ -x "$_c" ]]; then CPROJ="$_c"; break; fi
  done
fi
# Remote runners: name<TAB>ssh_host<TAB>list_command<TAB>attach_program per line.
# claude-dash-poll.sh fills the cache; this script only ever reads it.
REMOTES_FILE="${CLAUDE_DASH_REMOTES:-${XDG_CONFIG_HOME:-$HOME/.config}/claude-dash/remotes.tsv}"
REMOTE_CACHE="${CLAUDE_DASH_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/claude-dash}"
REMOTE_STALE="${CLAUDE_DASH_REMOTE_STALE:-45}"
UUID_RE='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
# Pane-to-conversation map that claude-tmux-continuity saves for the restore after
# a reboot. Only its age is read, for the header. Older than SNAPSHOT_STALE seconds
# means a restore would bring back an old state.
SNAPSHOT_FILE="${CLAUDE_DASH_SNAPSHOT:-$HOME/.claude/tmux-claude-sessions.tsv}"
SNAPSHOT_STALE="${CLAUDE_DASH_SNAPSHOT_STALE:-1800}"
# One empty file per live session whose conversation was checked and found to be
# the newest of its project (see fresh_check).
FRESH_CACHE="$REMOTE_CACHE/fresh"
# claude binary for the L bind. tmux popups run with a bare PATH.
CLAUDE_BIN="${CLAUDE_DASH_CLAUDE:-$(command -v claude 2>/dev/null || echo "$HOME/.local/bin/claude")}"

# ── palette (hoisted for future theming; blue/amber family, NOT a re-theme) ──

# fzf chrome hex scheme (was inline on the --color arg)
HL='#ffaf5f'; FGP='#ffffff'; BGP='#262626'; HLP='#ffd75f'; HDR='#87afaf'
INFO='#6c6c6c'; PTR='#ff5f5f'; PROMPT='#5fafd7'; BORDER='#5f87af'; LABEL='#afd7ff'

# Status/ANSI codes. Row color (C_*_ROW) is non-bold so a full waiting/busy
# row reads brighter than idle without being eye-searing; glyph keeps its own
# bolder hue (see build_row). Idle tuned a touch dimmer than shell for contrast.
C_WAIT=$'\033[1;31m'; C_BUSY=$'\033[1;33m'; C_SHELL=$'\033[1;36m'
C_IDLE=$'\033[2;37m'; C_DIM=$'\033[2m'; C_RESET=$'\033[0m'
C_WAIT_ROW=$'\033[31m'; C_BUSY_ROW=$'\033[33m'; C_SHELL_ROW=$'\033[36m'; C_IDLE_ROW=$'\033[2;37m'

# ── helpers ──────────────────────────────────────────────────────────────────

# Human-friendly elapsed time from epoch seconds.
elapsed_human() {
  local now delta
  now=${_NOW:-$(date +%s)}   # _NOW cached once per enumerate to avoid ~30 date spawns
  delta=$(( now - $1 ))
  if   (( delta < 60 ));    then echo "${delta}s"
  elif (( delta < 3600 ));  then echo "$(( delta / 60 ))m"
  elif (( delta < 86400 )); then echo "$(( delta / 3600 ))h"
  else                           echo "$(( delta / 86400 ))d"
  fi
}

# CTX gauge: raw ctx_pct string ("19%" or "-") → a single color-graded
# box-drawing block char, wrapped in its own color+reset. DISPLAY-ONLY — the
# caller must never feed this into data field 2 (raw ctx_pct stays numeric).
# Bins: <25 green ▁ · 25-50 green/amber ▃ · 50-75 amber ▅ · >75 red ▇ (near
# compaction). Non-numeric ("-", empty) → a single blank (no color), so the
# gauge column still aligns for dormant/no-data rows.
ctx_gauge() {
  local raw="${1:-}" n
  n="${raw%\%}"
  if [[ ! "$n" =~ ^[0-9]+$ ]]; then
    echo " "
    return 0
  fi
  if   (( n < 25 )); then echo $'\033[32m'"▁"$'\033[0m'
  elif (( n < 50 )); then echo $'\033[32m'"▃"$'\033[0m'
  elif (( n < 75 )); then echo $'\033[33m'"▅"$'\033[0m'
  else                    echo $'\033[31m'"▇"$'\033[0m'
  fi
}

# status_icon: single source-of-truth glyph mapping (Nerd Fonts v3,
# FontAwesome-legacy codepoints — font confirmed active: JetBrainsMono Nerd
# Font Mono, single-width). Plain glyph only, no color — callers wrap it in
# their own status color. If any codepoint renders as a box on a given
# terminal, swap it for a more common v3 glyph per the inline comment.
status_icon() {
  # ASCII fallback for terminals without a Nerd Font. Set CLAUDE_DASH_ASCII=1
  # (env) to get the plain glyphs ? > & . z instead of the icon codepoints.
  if [ -n "${CLAUDE_DASH_ASCII:-}" ]; then
    case "$1" in
      waiting) echo '?' ;; busy) echo '>' ;; shell) echo '&' ;;
      idle) echo '.' ;; dormant) echo 'z' ;; new) echo '+' ;; blocked) echo '!' ;; *) echo '?' ;;
    esac
    return
  fi
  case "$1" in
    blocked) printf '\xef\x81\xb1\n' ;;  # nf-fa-exclamation_triangle (U+F071)
    waiting) echo '' ;;  # nf-fa-hourglass, was ASCII "?"
    busy)    echo '' ;;  # nf-fa-play, was ASCII ">"
    shell)   echo '' ;;  # nf-fa-terminal, was ASCII "&"
    idle)    echo '' ;;  # nf-fa-circle, was ASCII "."
    dormant) echo '' ;;  # nf-fa-history, was ASCII "z"
    new)     echo '' ;;  # nf-fa-plus, was ASCII "+"
    *)       echo '' ;;  # nf-fa-question, fallback
  esac
}

# Raw model id → short display label. Pure function, single source of truth
# for both the list column and the preview "Model:" line.
model_label() {
  # claude-<family>-<major>[-<minor>][-<date>] -> "Family major.minor", e.g.
  # claude-opus-5-5 -> "Opus 5.5", claude-haiku-4-5-20251001 -> "Haiku 4.5".
  local id="$1" rest fam maj min
  case "$id" in ""|unknown|-) echo "?"; return 0 ;; esac
  rest="${id#claude-}"
  fam="${rest%%-*}"; rest="${rest#"$fam"}"; rest="${rest#-}"
  maj="${rest%%-*}"; rest="${rest#"$maj"}"; rest="${rest#-}"
  min="${rest%%-*}"
  # Legacy order claude-<major>-<minor>-<family>-<date> (e.g. claude-3-5-sonnet-*).
  if [[ "$fam" =~ ^[0-9]+$ && "$maj" =~ ^[0-9]+$ && "$min" =~ ^[a-z]+$ ]]; then
    local f2="$min"; min="$maj"; maj="$fam"; fam="$f2"
  elif [[ "$fam" =~ ^[0-9]+$ && "$maj" =~ ^[a-z]+$ ]]; then
    local f2="$maj"; maj="$fam"; min=""; fam="$f2"
  fi
  if [[ ! "$fam" =~ ^[a-z]+$ || ! "$maj" =~ ^[0-9]{1,2}$ ]]; then
    echo "${fam:-?}"
    return 0
  fi
  [[ "$min" =~ ^[0-9]{1,2}$ ]] && maj="$maj.$min"
  echo "$(tr '[:lower:]' '[:upper:]' <<< "${fam:0:1}")${fam:1} $maj"
}

# MAINCHAIN: last main-chain (non-sidechain) usage record from a transcript.
mainchain_usage_line() {
  local tf="$1"
  [[ -f "$tf" ]] || return 0
  tail -r "$tf" 2>/dev/null \
    | jq -Rc 'fromjson? | select((.message.usage != null) and (.isSidechain != true))' 2>/dev/null \
    | head -1 || true
}

# Resolve a transcript jsonl path for a given cwd + id. Exact match first
# (id == full sessionId, the common case). Falls back to a prefix glob when
# id is a short daemon jobId that is only the LEADING segment of the
# transcript's full UUID filename — confirmed live: bg job jobId "a8e0cf07"
# resolves to transcript "a8e0cf07-cf17-....jsonl", NOT literally
# "a8e0cf07.jsonl" (the socket IS named exactly by the short jobId; the
# transcript filename is not). Echoes the path if found, empty otherwise.
transcript_file() {
  local cwd="$1" id="$2"
  local slug tf cand
  slug="${cwd//\//-}"
  tf="$PROJECTS_DIR/$slug/$id.jsonl"
  if [[ -f "$tf" ]]; then
    echo "$tf"
    return 0
  fi
  cand=$(ls "$PROJECTS_DIR/$slug/$id"*.jsonl 2>/dev/null | head -1) || true
  echo "${cand:-}"
}

# Context % from transcript jsonl. Echoes "<pct>%<TAB><raw-model-id>" (model id
# is the raw id, NOT the label — model_label() maps it downstream).
# Usage: context_pct <cwd> <sessionId>
context_pct() {
  local cwd="$1" sid="$2"
  local tf model total window pct
  tf=$(transcript_file "$cwd" "$sid")
  if [[ -z "$tf" || ! -f "$tf" ]]; then
    printf '%s\t%s\t%s\n' "-" "unknown" "0"
    return 0
  fi
  # Main-chain-only (skips isSidechain subagent lines; same filter as
  # mainchain_usage_line, which stays exported for the preview). Selection and
  # field extraction are one jq instead of two — this runs per row on every open.
  # Context occupancy = prompt tokens (input + cache read + cache creation).
  # output_tokens is the generated reply, not window occupancy at request time.
  # No usage line -> model/total empty -> the guard below prints "-", same as before.
  # Third value: when that reply was written (epoch, 0 if unknown). It is the last
  # real activity. The file's mtime is not: resuming a conversation appends
  # bookkeeping lines, so every restored session would read as active just now.
  local last_ts
  IFS=$'\t' read -r model total last_ts < <(tail -r "$tf" 2>/dev/null | jq -Rr '
    fromjson? | select((.message.usage != null) and (.isSidechain != true))
    | [ (.message.model // "unknown" | if . == "" then "unknown" else . end),
        (.message.usage | ((.input_tokens//0)+(.cache_read_input_tokens//0)+(.cache_creation_input_tokens//0))),
        ((.timestamp // "") | (try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch 0)) ]
    | @tsv' 2>/dev/null | head -1)
  [[ "$last_ts" =~ ^[0-9]+$ ]] || last_ts=0
  if [[ -z "$total" || ! "$total" =~ ^[0-9]+$ ]]; then
    printf '%s\t%s\t%s\n' "-" "${model:-unknown}" "0"
    return 0
  fi
  # The transcript records no context-window size, so infer it from the model.
  # Current-generation Claude models all have a 1M-token window natively (Opus
  # 4.5-4.8, Sonnet 4.5/4.6/5, Fable/Mythos 5); only Haiku and legacy 3.x/2.x
  # models are 200k. So default to 1M and treat 200k as the exception.
  # CLAUDE_DASH_200K_MODEL_RE overrides the 200k-model regex. The <=200k guard is
  # a safety net — a session over 200k tokens is by definition on a 1M window.
  window=1000000
  if (( total <= 200000 )) && [[ "$model" =~ ${CLAUDE_DASH_200K_MODEL_RE:-haiku|claude-3|claude-2|claude-instant} ]]; then
    window=200000
  fi
  pct=$(( total * 100 / window ))
  (( pct > 99 )) && pct=99
  printf '%s\t%s\t%s\n' "${pct}%" "$model" "$last_ts"
}

# last_before <transcript> <iso-utc>: newest timestamp in the transcript that is
# earlier than the given time, as YYYY-MM-DDTHH:MM:SS, or nothing.
last_before() {
  grep -o '"timestamp":"[^"]*"' "$1" 2>/dev/null | cut -c14-32 \
    | awk -v t="$2" '$0 < t && $0 > l { l = $0 } END { if (l != "") print l }' || true
}

# iso_epoch <YYYY-MM-DDTHH:MM:SS (UTC)>: epoch seconds, 0 if it does not parse.
iso_epoch() {
  date -j -u -f '%Y-%m-%dT%H:%M:%S' "$1" +%s 2>/dev/null || date -u -d "${1}Z" +%s 2>/dev/null || echo 0
}

# fresh_check <pid> <sid> <cwd> <startedAt-ms>: was this conversation the newest
# of its project when the session started? Sets FRESH (a variable, not output:
# this runs once per row and a subshell costs more than the check) to "OK" when
# it was, "-" when that cannot be told, and "STALE|<sid>|<epoch>" when another interactive
# conversation of the same project had later activity before the session started,
# which is what a restore from an old session map looks like. Conversations that
# are live elsewhere, that you parked with x or left with L (all in FRESH_SKIP),
# or that a headless run (claude -p) wrote do not count. A "newest" verdict cannot change while the
# session lives, so it is cached in FRESH_CACHE; a stale one is checked again on
# every open, because the newer conversation may have become live since.
fresh_check() {
  local pid="$1" sid="$2" cwd="$3" started="$4"
  local key dir tf t_iso mine mine_epoch o osid omt olast best="" best_sid=""
  if [[ ! "$started" =~ ^[0-9]+$ || "$started" == 0 || ! "$sid" =~ ^$UUID_RE$ || ! "$pid" =~ ^[0-9]+$ ]]; then
    FRESH="-"; return 0
  fi
  key="$FRESH_CACHE/$pid.$sid.$started"
  if [[ -e "$key" ]]; then FRESH="OK"; return 0; fi
  dir="$PROJECTS_DIR/${cwd//\//-}"; tf="$dir/$sid.jsonl"
  if [[ ! -f "$tf" ]]; then FRESH="-"; return 0; fi
  t_iso=$(date -u -r "$(( started / 1000 ))" +%Y-%m-%dT%H:%M:%S 2>/dev/null \
          || date -u -d "@$(( started / 1000 ))" +%Y-%m-%dT%H:%M:%S 2>/dev/null || true)
  if [[ -z "$t_iso" ]]; then FRESH="-"; return 0; fi
  # Nothing before the start: the conversation began in this session.
  mine=$(last_before "$tf" "$t_iso")
  if [[ -n "$mine" ]]; then
    mine_epoch=$(iso_epoch "$mine")
    # Also skip a conversation named on the command line of a claude that has not
    # registered a session yet (one stopped at a trust prompt after a restore).
    local skip="${FRESH_SKIP:-|}" a
    while read -r a; do
      [[ -n "$a" ]] && skip="${skip}${a: -36}|"
    done < <(ps -Ao command= 2>/dev/null | grep -oE -- "--resume[= ]+$UUID_RE" || true)
    while read -r omt o; do
      [[ "$omt" =~ ^[0-9]+$ && -n "$o" ]] || continue
      (( omt > mine_epoch )) || continue          # last written before mine: cannot be newer
      osid="${o##*/}"; osid="${osid%.jsonl}"
      [[ "$osid" == "$sid" ]] && continue
      [[ "$skip" == *"|${osid}|"* ]] && continue
      grep -q -m1 '"entrypoint":"cli"' "$o" 2>/dev/null || continue
      olast=$(last_before "$o" "$t_iso")
      if [[ -n "$olast" && "$olast" > "$mine" && "$olast" > "$best" ]]; then best="$olast"; best_sid="$osid"; fi
    done < <(stat -f '%m %N' "$dir"/*.jsonl 2>/dev/null || stat -c '%Y %n' "$dir"/*.jsonl 2>/dev/null || true)
  fi
  if [[ -n "$best_sid" ]]; then
    FRESH="STALE|${best_sid}|$(iso_epoch "$best")"
  else
    { mkdir -p "$FRESH_CACHE" && : > "$key"; } 2>/dev/null || true
    FRESH="OK"
  fi
}

# Mtime of transcript jsonl in epoch seconds (fall back to 0).
transcript_mtime() {
  local cwd="$1" sid="$2"
  local tf result
  tf=$(transcript_file "$cwd" "$sid")
  if [[ -n "$tf" && -f "$tf" ]]; then
    result=$(stat -f %m "$tf" 2>/dev/null || true)
    echo "${result:-0}"
  else
    echo "0"
  fi
}

# Look up a tty in the pane-map temp file.
# Prints "sess|win|pane" or "" if not found.
pane_lookup() {
  local tty="$1" mapfile="$2"
  awk -F'|' -v key="$tty" '$1==key {print $2"|"$3"|"$4; exit}' "$mapfile"
}

# blocked_reason <tmux-target>: what a claude pane with no session is waiting on,
# read off its screen. A short word for the LAST column; the preview shows the
# screen itself, so an unknown prompt is still readable there.
blocked_reason() {
  local scr
  scr=$(tmux capture-pane -p -t "$1" 2>/dev/null || true)
  case "$scr" in
    *"Trust this folder"*|*"trust the files in this folder"*) echo "trust prompt" ;;
    *"Select login method"*)                                  echo "login" ;;
    *"Bypass Permissions mode"*)                              echo "confirm mode" ;;
    *"Resume Session"*)                                       echo "resume picker" ;;
    *)                                                        echo "no session" ;;
  esac
}

# bg_instance: given a bg job's jobId (jq `.jobId` from the session json —
# the sessionId has been observed to diverge from the jobId on current CC
# builds, so it is NOT derived from the sessionId), return the daemon <inst>
# dir name that owns its pty/rv socket. Both pty (active job) and rv (spare)
# subdirs are globbed so a spare's socket is still discoverable.
# /tmp/cc-daemon-$(id -u)/<inst>/{pty,rv}/<jobId>.sock. Returns "" if none
# found. Relies on nullglob already being set by the caller.
bg_instance() {
  local sock
  for sock in /tmp/cc-daemon-"$(id -u)"/*/pty/"$1".sock /tmp/cc-daemon-"$(id -u)"/*/rv/"$1".sock; do
    sock="${sock%/pty/*}"
    sock="${sock%/rv/*}"
    echo "${sock##*/}"
    return 0
  done
}

# build_row emits exactly the 13-field tab row:
#   1=glyph_disp 2=ctx_pct 3=proj 4=tmux_target 5=act_str 6=sortkey
#   7=jump_target 8=waiting_for 9=pid 10=cwd 11=sid 12=act_epoch 13=display
# Merged and single rows BOTH go through here — single source of the field
# contract. args: sid cwd pid status waiting_for updated_at tmux_target jump_target [xscript_id]
# xscript_id (9th arg, optional) is the id used to resolve the transcript
# jsonl for context%/mtime — defaults to sid. bg rows pass the daemon jobId
# here (transcript is jobId-named), while field 11 (sid) always stays the
# REAL resumable sessionId regardless of xscript_id.
build_row() {
  local sid="$1" cwd="$2" pid="$3" sess_status="$4" waiting_for="$5" updated_at="$6" tmux_target="$7" jump_target="$8"
  local xscript_id="${9:-$sid}"
  # Optional: the session's claude version and its startedAt (epoch ms), both
  # from the session json. They feed the notes after the LAST column and field 14.
  local sess_version="${10:--}" started_at="${11:-0}"

  # Status glyph (Nerd Font icon via status_icon, single source of truth) +
  # sort key + color. rowcolor tints the WHOLE display row (D-ROWCOLOR):
  # active states brighter, idle dimmer; glyph keeps its own (bolder) hue
  # via gcolor — the icon inherits the status hue.
  local statkey glyph sortkey gcolor rowcolor
  case "$sess_status" in
    waiting) statkey="waiting" ; sortkey=0 ; gcolor="$C_WAIT"  ; rowcolor="$C_WAIT_ROW"  ;;
    busy)    statkey="busy"    ; sortkey=1 ; gcolor="$C_BUSY"  ; rowcolor="$C_BUSY_ROW"  ;;
    shell)   statkey="shell"   ; sortkey=2 ; gcolor="$C_SHELL" ; rowcolor="$C_SHELL_ROW" ;;  # live, has a background shell
    idle)    statkey="idle"    ; sortkey=3 ; gcolor="$C_IDLE"  ; rowcolor="$C_IDLE_ROW"  ;;
    *)       statkey=""        ; sortkey=4 ; gcolor="$C_RESET" ; rowcolor=""             ;;
  esac
  glyph=$(status_icon "$statkey")
  local glyph_disp="${gcolor}${glyph}"$'\033[0m'

  # Context % + model label
  local ctx_pct model_id model_lbl last_ts
  IFS=$'\t' read -r ctx_pct model_id last_ts < <(context_pct "$cwd" "$xscript_id" || true)
  ctx_pct="${ctx_pct:--}"
  model_lbl=$(model_label "$model_id")

  # Last activity: the last reply in the transcript, then the transcript mtime
  # (no reply yet), then updatedAt epoch ms.
  local tmtime act_epoch act_str
  if [[ "${last_ts:-0}" =~ ^[0-9]+$ && "${last_ts:-0}" != 0 ]]; then
    tmtime="$last_ts"
  else
    tmtime=$(transcript_mtime "$cwd" "$xscript_id" || true)
  fi
  tmtime="${tmtime:-0}"
  if [[ "$tmtime" != "0" ]]; then
    act_epoch="$tmtime"
  else
    act_epoch=$(( updated_at / 1000 ))
  fi
  act_str=$(elapsed_human "$act_epoch" || true)
  act_str="${act_str:-?}"

  # Project basename (parameter expansion — no subshell)
  local proj="${cwd:-unknown}"
  proj="${proj##*/}"

  # Claude Desktop app session (no tmux pane): tag it so it doesn't read as a
  # duplicate of a tmux row in the same project. Display only; field 3 stays raw
  # for sorting. Name is cut to 14 so the tag survives the 20-col truncation.
  local proj_disp="$proj" target_disp="$tmux_target"
  if [[ "${app_pids:-}" == *"|${pid}|"* ]]; then
    proj_disp="${proj:0:14} (app)"
    target_disp="Claude Desktop"
  fi

  # Padded display column (field 13). NO ANSI inside disp itself — ANSI
  # corrupts %-Ns width math. Dim │ separators between MODEL|PROJECT,
  # PROJECT|TARGET, TARGET|LAST are plain chars (1 col each, printf-safe).
  # ANSI (gauge + row color) is composed OUTSIDE disp, same pattern as glyph.
  local disp
  printf -v disp '%-4s %-10.10s │ %-20.20s │ %-20.20s │ %-4s' \
    "$ctx_pct" "$model_lbl" "$proj_disp" "$target_disp" "$act_str"

  # CTX gauge token (display-only, field 13; ctx_pct in field 2 stays raw).
  local gauge_tok
  gauge_tok=$(ctx_gauge "$ctx_pct")
  local disp_colored="${rowcolor}${disp}${C_RESET}"

  # Notes after the LAST column, the only one that is not padded. "older chat":
  # a newer conversation of this project existed when the session started (L
  # switches to it). "v<n>": the session runs another claude build than the one
  # installed, so it has not been restarted since the update.
  local fresh notes="" FRESH="-"
  fresh_check "$pid" "$sid" "$cwd" "$started_at" || true
  fresh="${FRESH:--}"
  [[ "$fresh" == STALE\|* ]] && notes="${notes}  ${C_BUSY}older chat${C_RESET}"
  if [[ -n "${INSTALLED_VER:-}" && "$sess_version" != "-" && "$sess_version" != "$INSTALLED_VER" ]]; then
    notes="${notes}  ${C_DIM}v${sess_version}${C_RESET}"
  fi

  # Data fields 1-12 (sort/jump/preview, unchanged) + display field 13.
  # field 13 = "<glyph_disp> <gauge_tok> <rowcolor><disp><reset><notes>" — added a
  # space between gauge_tok and disp (was cramped as "▁14%"; now "▁ 14%").
  # Field 14 (live rows only) = fresh_check's verdict: OK, -, or STALE|<sid>|<epoch>.
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s %s %s\t%s\n' \
    "$glyph_disp" "$ctx_pct" "$proj" "$tmux_target" "$act_str" "$sortkey" \
    "$jump_target" "$waiting_for" "$pid" "$cwd" "$sid" "$act_epoch" "$glyph_disp" "$gauge_tok" "${disp_colored}${notes}" "$fresh"
}

# ── build tty→pane map ───────────────────────────────────────────────────────
# Written to a temp file: one line per pane:
#   stripped_tty|sess|win|pane|path|cmd

TTY_MAP_FILE=$(mktemp /tmp/claude-dash-ttymap.XXXXXX)
trap 'rm -f "$TTY_MAP_FILE"' EXIT

if command -v tmux >/dev/null 2>&1 && tmux info >/dev/null 2>&1; then
  tmux list-panes -a \
    -F '#{pane_tty}|#{session_name}|#{window_index}|#{pane_index}|#{pane_current_path}|#{pane_current_command}' \
    2>/dev/null \
  | while IFS='|' read -r ptty sess win pane path cmd; do
      key="${ptty##*/}"
      printf '%s|%s|%s|%s|%s|%s\n' "$key" "$sess" "$win" "$pane" "$path" "$cmd"
    done > "$TTY_MAP_FILE" || true
fi

# ── enumerate sessions ────────────────────────────────────────────────────────

# remote_rows: 13-field rows from the poller cache, one file per runner. Reads
# local files only. Every cache field is data: name validated, epochs numeric,
# non-printable bytes stripped. A cache older than REMOTE_STALE seconds is shown
# dim with its age.
remote_rows() {
  [[ -f "$REMOTES_FILE" ]] || return 0
  local rname _h _c _a cache mt now age stale label name created act att lastact sortkey disp out="" rcolor glyph rgauge dproj dtarget djob
  now=${_NOW:-$(date +%s)}
  rgauge=$(ctx_gauge "-")
  while IFS=$'\t' read -r rname _h _c _a || [[ -n "$rname" ]]; do
    [[ -z "$rname" || "$rname" == \#* ]] && continue
    [[ "$rname" =~ ^[a-z0-9-]{1,20}$ ]] || continue
    cache="$REMOTE_CACHE/remote-$rname.tsv"
    [[ -f "$cache" ]] || continue
    mt=$(stat -f %m "$cache" 2>/dev/null || stat -c %Y "$cache" 2>/dev/null || echo "")
    [[ "$mt" =~ ^[0-9]+$ ]] || continue
    age=$(( now - mt )); (( age < 0 )) && age=0
    stale=0; (( age > REMOTE_STALE )) && stale=1
    while IFS=$'\t' read -r label name created act att _extra || [[ -n "$label" ]]; do
      label=$(printf '%s' "$label" | LC_ALL=C tr -cd '[:print:]')
      name=$(printf '%s' "$name" | LC_ALL=C tr -cd '[:print:]')
      [[ -n "$att" && "$name" =~ ^[A-Za-z0-9_.-]{1,80}$ && "$label" =~ ^[A-Za-z0-9_.-]{1,40}$ ]] || continue
      [[ "$created" =~ ^[0-9]+$ && "$act" =~ ^[0-9]+$ ]] || continue
      if (( stale )); then
        lastact="stale $(_NOW=$now elapsed_human "$mt")"; sortkey=5; rcolor="$C_IDLE_ROW"
      else
        lastact=$(_NOW=$now elapsed_human "$act"); sortkey=3; rcolor=""
      fi
      # <runner>_<project>_<job>: project in its own column, job next to the runner.
      # A long job is cut in the middle, because its end is what tells two apart.
      # Any other name is shown as it is. Fields 3, 4 and 7 keep the full name.
      dproj="$name"; dtarget="${rname}:${label}"
      if [[ "$name" == "${rname}"_?*_?* ]]; then
        djob="${name##*_}"; dproj="${name#"${rname}"_}"; dproj="${dproj%_*}"
        dtarget="$rname $djob"
        if (( ${#dtarget} > 20 && ${#djob} > 7 )); then
          dtarget="${dtarget:0:13}..${djob: -5}"
        fi
      fi
      # Same padded columns as local rows (CTX% MODEL │ PROJECT │ TARGET │ LAST);
      # a remote row has no ctx or model data, so those read "-".
      printf -v disp '%-4s %-10.10s │ %-20.20s │ %-20.20s │ %-4s' "-" "-" "$dproj" "$dtarget" "$lastact"
      glyph="${rcolor}${C_DIM}↗${C_RESET}"
      out="${out}${glyph}	-	${name}	(${rname}:${label})	${lastact}	${sortkey}	REMOTE|${rname}|${name}	-	-	-	-	${act}	${glyph} ${rgauge} ${rcolor}${disp}${C_RESET}
"
    done < "$cache"
  done < "$REMOTES_FILE"
  printf '%s' "$out"
}

enumerate_sessions() {
  local mode="${1:-status}"
  local rows="" row live_sids="" app_pids=""
  _NOW=$(date +%s)
  shopt -s nullglob

  # Daemon instance dirs, computed once. Today there is a single instance —
  # correlation for interactive records degrades to cwd-grouping when exactly
  # one instance dir exists (see correlation_assumption in PLAN).
  local -a INSTANCE_DIRS=()
  local _d
  for _d in /tmp/cc-daemon-"$(id -u)"/*/; do
    _d="${_d%/}"
    INSTANCE_DIRS+=("${_d##*/}")
  done

  # PASS 1: collect surviving, non-spare records into an array. Nothing is
  # emitted here — DAEMON-MERGE (below) decides how records become rows.
  local -a records=()

  # PASS 0: read each session json once (one jq per file, so a malformed file
  # only drops itself), then resolve every pid with ONE ps call. This used to be
  # three ps spawns per session (liveness, cmdline, tty) plus an awk for the pane
  # lookup; after the macOS 27 upgrade a spawn cost ~20ms under background load
  # and this loop dominated the popup's open time. Lookups scan small indexed
  # arrays (bash 3.2: no declare -A) — never ${blob#*key}, which backtracks
  # pathologically on a large string.
  local -a S_FIELDS=() P_PID=() P_TTY=() P_CMD=() M_KEY=() M_VAL=()
  local pidlist="" fields fpid pp pt pc mk ms mw mp _rest _k si pi
  for f in "$SESSIONS_DIR"/*.json; do
    [[ -f "$f" ]] || continue
    # Parse all fields in one jq call, including daemon `kind` (defaults to
    # "interactive" for pre-daemon session json that predates this field).
    # jobId stays LAST: it is the one field that may be empty (see the note on
    # empty tab fields below), and a trailing empty field is harmless.
    fields=$(jq -r '[.pid//"", (.status//"idle"), (.waitingFor//"-"), (.cwd//""), (.sessionId//""), (.updatedAt//0), (.kind // "interactive"), (.entrypoint // "cli"), (.version // "-" | tostring | if . == "" then "-" else . end), (.startedAt // 0 | tonumber? // 0), (.jobId // "")] | @tsv' "$f" 2>/dev/null) || continue
    fpid="${fields%%$'\t'*}"
    [[ -z "$fpid" ]] && continue
    S_FIELDS+=("$fields")
    pidlist="${pidlist:+$pidlist,}$fpid"
  done
  if [[ -n "$pidlist" ]]; then
    # Dead pids are simply absent from the output (ps exits non-zero for them).
    while read -r pp pt pc; do
      [[ -n "$pp" ]] || continue
      P_PID+=("$pp"); P_TTY+=("$pt"); P_CMD+=("$pc")
    done < <(ps -o pid=,tty=,command= -p "$pidlist" 2>/dev/null || true)
  fi
  if [[ -s "$TTY_MAP_FILE" ]]; then
    while IFS='|' read -r mk ms mw mp _rest; do
      M_KEY+=("$mk"); M_VAL+=("$ms|$mw|$mp")
    done < "$TTY_MAP_FILE"
  fi

  # Installed claude build, read off the launcher symlink (native installer:
  # ~/.local/bin/claude -> .../versions/<n>). Empty when it cannot be told, and
  # then no row gets a version note.
  INSTALLED_VER=""
  if [[ -L "$CLAUDE_BIN" ]]; then
    INSTALLED_VER=$(readlink "$CLAUDE_BIN" 2>/dev/null || true)
    INSTALLED_VER="${INSTALLED_VER##*/}"
    [[ "$INSTALLED_VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || INSTALLED_VER=""
  fi

  # FRESH_SKIP: conversations fresh_check must not report as "the newer one":
  # parked with x, left on purpose with L, or live in another session (added in
  # the loop below).
  FRESH_SKIP="|"
  local live_ttys="|" _ns _l
  if [[ -f "$NAMES_FILE" ]]; then
    while IFS=$'\t' read -r _ns _l; do
      [[ -n "$_ns" ]] && FRESH_SKIP="${FRESH_SKIP}${_ns}|"
    done < "$NAMES_FILE"
  fi
  if [[ -f "$FRESH_CACHE/left-behind" ]]; then
    while read -r _ns; do
      [[ -n "$_ns" ]] && FRESH_SKIP="${FRESH_SKIP}${_ns}|"
    done < "$FRESH_CACHE/left-behind"
  fi

  for (( si=0; si<${#S_FIELDS[@]}; si++ )); do
    local pid sess_status waiting_for cwd sid updated_at kind entrypoint sver started jobid
    IFS=$'\t' read -r pid sess_status waiting_for cwd sid updated_at kind entrypoint sver started jobid <<< "${S_FIELDS[$si]}"

    # Dead-pid filter — stale files persist after pid dies
    pi=-1
    for (( _k=0; _k<${#P_PID[@]}; _k++ )); do
      [[ "${P_PID[$_k]}" == "$pid" ]] && { pi=$_k; break; }
    done
    (( pi < 0 )) && continue
    live_sids="${live_sids}${sid}"$'\n'
    FRESH_SKIP="${FRESH_SKIP}${sid}|"
    _l="${P_TTY[$pi]}"; live_ttys="${live_ttys}${_l##*/}|"
    # Sessions run by the Claude Desktop app get an "(app)" tag in build_row.
    [[ "$entrypoint" == "claude-desktop" ]] && app_pids="${app_pids}|${pid}|"

    # SPARE-FILTER: primary signal is `--bg-spare` on the process cmdline.
    # The ~232B stub session json (no usage lines) and the `rv/<id>.sock`
    # under the daemon instance dir are corroborating signals only — the
    # cmdline check is authoritative and runs first, before any kind-based
    # grouping, since a spare proc's session json can carry kind=bg too.
    local cmdline="${P_CMD[$pi]}"
    [[ "$cmdline" == *--bg-spare* ]] && continue

    # Resolve tty → pane via the map loaded above (same first-match semantics
    # as pane_lookup, which stays exported for the preview subprocess)
    local raw_tty tty pane_info jump_target tmux_target
    raw_tty="${P_TTY[$pi]}"
    tty="${raw_tty##*/}"
    pane_info=""
    for (( _k=0; _k<${#M_KEY[@]}; _k++ )); do
      [[ "${M_KEY[$_k]}" == "$tty" ]] && { pane_info="${M_VAL[$_k]}"; break; }
    done

    if [[ -n "$pane_info" ]]; then
      local p_sess p_win p_pane
      IFS='|' read -r p_sess p_win p_pane <<< "$pane_info"
      tmux_target="$p_sess:$p_win.$p_pane"
      jump_target="$p_sess|$p_win|$p_pane"
    else
      tmux_target="-"
      jump_target="-"
    fi

    # Instance correlation (see .kind read + correlation_assumption).
    local instance
    if [[ "$kind" == "bg" ]]; then
      instance=$(bg_instance "$jobid")
    else
      # Interactive session json carries no instance/daemon-id field in
      # 2.1.202 (confirmed against a live interactive record) — fall back
      # to the sole instance dir when exactly one exists.
      if [[ "${#INSTANCE_DIRS[@]}" -eq 1 ]]; then
        instance="${INSTANCE_DIRS[0]}"
      else
        instance=""
      fi
    fi
    # NEVER let a tab-delimited record field be empty: IFS=$'\t' `read`
    # collapses RUNS of tab (an IFS-whitespace char) exactly like it collapses
    # runs of space, so two adjacent tabs (an empty field) silently swallow a
    # column and shift every field after it. "-" is this script's existing
    # placeholder for "no value" (see tmux_target/jump_target above).
    instance="${instance:--}"

    records+=("$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
      "$kind" "$sid" "$pid" "$cwd" "$instance" "$sess_status" "$waiting_for" "$updated_at" "$tmux_target" "$jump_target" "${sver:--}" "${started:-0}" "$jobid")")
  done

  # DAEMON-MERGE: correlate bg jobs with interactive clients into ONE logical
  # row when they share the same daemon instance + cwd (correlation_assumption
  # in PLAN). bash 3.2 (macOS default, no associative arrays) — parse each
  # tab-record once into parallel indexed arrays, then correlate by linear
  # scan. The fleet this runs against is a handful of sessions, so O(n^2) is
  # cheap and keeps this bash-3.2-safe without reaching for `declare -A`.
  local -a R_KIND=() R_SID=() R_PID=() R_CWD=() R_INSTANCE=() R_STATUS=() R_WAITING=() R_UPDATED=() R_TMUX=() R_JUMP=() R_JOBID=() R_VER=() R_STARTED=()
  local rec rk rsid rpid rcwd rinstance rstatus rwaiting rupdated rtmux rjump rver rstarted rjobid
  for rec in ${records[@]+"${records[@]}"}; do
    IFS=$'\t' read -r rk rsid rpid rcwd rinstance rstatus rwaiting rupdated rtmux rjump rver rstarted rjobid <<< "$rec"
    R_KIND+=("$rk"); R_SID+=("$rsid"); R_PID+=("$rpid"); R_CWD+=("$rcwd")
    R_INSTANCE+=("$rinstance"); R_STATUS+=("$rstatus"); R_WAITING+=("$rwaiting")
    R_UPDATED+=("$rupdated"); R_TMUX+=("$rtmux"); R_JUMP+=("$rjump"); R_JOBID+=("$rjobid")
    R_VER+=("$rver"); R_STARTED+=("$rstarted")
  done

  local n=${#R_KIND[@]}
  local consumed_interactive="|"   # pipe-delimited set of consumed record indices
  local bi ij sj

  for (( bi=0; bi<n; bi++ )); do
    [[ "${R_KIND[$bi]}" == "bg" ]] || continue
    local bg_key="${R_INSTANCE[$bi]}|${R_CWD[$bi]}"

    # ≥2 bg jobs sharing the same instance+cwd cannot be uniquely paired with
    # a single interactive client — emit each separately rather than mis-pair
    # (correlation_assumption edge case).
    local bg_sibling_count=0
    for (( sj=0; sj<n; sj++ )); do
      [[ "${R_KIND[$sj]}" == "bg" && "${R_INSTANCE[$sj]}|${R_CWD[$sj]}" == "$bg_key" ]] && bg_sibling_count=$((bg_sibling_count+1))
    done

    local match_ij=-1 match_count=0
    for (( ij=0; ij<n; ij++ )); do
      [[ "${R_KIND[$ij]}" == "interactive" ]] || continue
      [[ "${R_INSTANCE[$ij]}|${R_CWD[$ij]}" == "$bg_key" ]] || continue
      case "$consumed_interactive" in *"|${ij}|"*) continue ;; esac
      match_count=$((match_count+1))
      match_ij=$ij
    done

    if [[ "$bg_sibling_count" -eq 1 && "$match_count" -eq 1 ]]; then
      # MERGE: bg job has identity/status/model/context authority; the
      # interactive client contributes the tmux pane it owns (Enter jumps
      # there, since only the interactive client has a controlling tty).
      row=$(build_row "${R_SID[$bi]}" "${R_CWD[$bi]}" "${R_PID[$bi]}" "${R_STATUS[$bi]}" \
                       "${R_WAITING[$bi]}" "${R_UPDATED[$bi]}" "${R_TMUX[$match_ij]}" "${R_JUMP[$match_ij]}" \
                       "${R_JOBID[$bi]}" "${R_VER[$bi]}" "${R_STARTED[$bi]}")
      consumed_interactive="${consumed_interactive}${match_ij}|"
    else
      # DEGRADATION MARKERS: the MERGE condition failed. Distinguish three
      # outcomes so future daemon-layout breakage is VISIBLE instead of
      # masquerading as a normal detach (the f5v/un0 regression class was
      # invisible until the user noticed a row "going nowhere"). Field 7
      # (jump_target) stays "-" for all three — a bg job never has its own
      # controlling tty, so Enter safely no-ops regardless of marker.
      local target
      if [[ "$bg_sibling_count" -ge 2 ]]; then
        # 1. AMBIGUOUS: ≥2 bg jobs share instance+cwd — cannot uniquely pair
        # with a single interactive client. Label instead of silently
        # emitting separate detached rows.
        target="ambiguous?"
      else
        # sibling==1, no unique interactive match. Distinguish "identity
        # failed to resolve" (unlinked?) from "identity resolved fine,
        # legitimately no interactive client" (detached) by checking the
        # same signals the merge itself depends on: instance dir, jobId,
        # transcript, socket.
        local xtf sock_found=""
        xtf=$(transcript_file "${R_CWD[$bi]}" "${R_JOBID[$bi]}")
        for _s in /tmp/cc-daemon-"$(id -u)"/*/pty/"${R_JOBID[$bi]}"*.sock; do [[ -e "$_s" ]] && sock_found=1 && break; done
        if [[ "${R_INSTANCE[$bi]}" == "-" || -z "${R_JOBID[$bi]}" || -z "$xtf" || -z "$sock_found" ]]; then
          # 2. UNLINKED: daemon identity failed to resolve — the regression
          # class this marker exists to surface (broken socket/transcript
          # naming assumptions, missing instance dir, etc).
          target="unlinked?"
        else
          # 3. DETACHED: identity resolved fine, this bg job simply has no
          # interactive client right now — expected, legitimate, fine.
          target="detached"
        fi
      fi
      row=$(build_row "${R_SID[$bi]}" "${R_CWD[$bi]}" "${R_PID[$bi]}" "${R_STATUS[$bi]}" \
                       "${R_WAITING[$bi]}" "${R_UPDATED[$bi]}" "$target" "-" \
                       "${R_JOBID[$bi]}" "${R_VER[$bi]}" "${R_STARTED[$bi]}")
    fi
    rows="${rows}${row}
"
  done

  # Every UNCONSUMED interactive record is a plain single row — unchanged
  # behavior for interactive sessions with no bg job.
  for (( ij=0; ij<n; ij++ )); do
    [[ "${R_KIND[$ij]}" == "interactive" ]] || continue
    case "$consumed_interactive" in *"|${ij}|"*) continue ;; esac
    row=$(build_row "${R_SID[$ij]}" "${R_CWD[$ij]}" "${R_PID[$ij]}" "${R_STATUS[$ij]}" \
                     "${R_WAITING[$ij]}" "${R_UPDATED[$ij]}" "${R_TMUX[$ij]}" "${R_JUMP[$ij]}" \
                     "${R_SID[$ij]}" "${R_VER[$ij]}" "${R_STARTED[$ij]}")
    rows="${rows}${row}
"
  done

  # Drop "newest" verdicts of sessions that are gone (file name: pid.sid.startedAt).
  local _ff _fp live_pids="|"
  for _fp in ${P_PID[@]+"${P_PID[@]}"}; do live_pids="${live_pids}${_fp}|"; done
  for _ff in "$FRESH_CACHE"/*.*.*; do
    _fp="${_ff##*/}"; _fp="${_fp%%.*}"
    [[ "$live_pids" == *"|${_fp}|"* ]] || rm -f "$_ff" 2>/dev/null || true
  done

  # BLOCKED: a tmux pane whose foreground program is claude, on a tty that no
  # live session json claims. claude writes that json only once the session is
  # up, so this is a claude stopped at a prompt before it: "Trust this folder?"
  # after a restore, a login, the --resume picker. Without a row it would just be
  # missing from the list. Sorts above everything (sortkey -1); Enter jumps there.
  if [[ -s "$TTY_MAP_FILE" ]]; then
    local bk bs bw bp bpath bcmd breason bglyph bgauge bdisp
    bgauge=$(ctx_gauge "-")
    bglyph="${C_WAIT}$(status_icon blocked)${C_RESET}"
    while IFS='|' read -r bk bs bw bp bpath bcmd; do
      # The native build's process name is its version number, e.g. 2.1.353.
      [[ "$bcmd" == claude || "$bcmd" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || continue
      [[ "$live_ttys" == *"|${bk}|"* ]] && continue
      breason=$(blocked_reason "$bs:$bw.$bp")
      printf -v bdisp '%-4s %-10.10s │ %-20.20s │ %-20.20s │ %-4s' "-" "blocked" "${bpath##*/}" "$bs:$bw.$bp" "$breason"
      rows="${rows}${bglyph}	-	${bpath##*/}	${bs}:${bw}.${bp}	${breason}	-1	${bs}|${bw}|${bp}	${breason}	-	${bpath}	-	${_NOW}	${bglyph} ${bgauge} ${C_WAIT_ROW}${bdisp}${C_RESET}	BLOCKED
"
    done < "$TTY_MAP_FILE"
  fi

  # Dormant (resumable) = sessions YOU slept via x (recorded in NAMES_FILE) that
  # aren't currently live. Not a scan of every old transcript — just your parked
  # sessions. Keyed by exact sessionId; resume targets that precise conversation.
  if [[ -f "$NAMES_FILE" ]]; then
    local seen="" dcount=0 nsid nname ncwd nslug ntf nmt ndact nzdisp
    while IFS=$'\t' read -r nsid nname ncwd; do
      [[ -n "$nsid" && -n "$ncwd" ]] || continue
      case "$seen" in *"|${nsid}|"*) continue ;; esac   # newest entry per sid wins
      seen="${seen}|${nsid}|"
      [[ $'\n'"$live_sids" == *$'\n'"$nsid"$'\n'* ]] && continue   # resumed/live now → skip (builtin; was a grep spawn per slept session)
      nslug="${ncwd//\//-}"
      ntf="$PROJECTS_DIR/$nslug/$nsid.jsonl"
      [[ -f "$ntf" ]] || continue                        # transcript gone → can't resume
      nmt=$(stat -f %m "$ntf" 2>/dev/null || echo 0)
      ndact=$(elapsed_human "$nmt" 2>/dev/null || echo "-")
      [[ -n "$nname" ]] || nname="${ncwd##*/}"
      # Matching gauge-prefix + separators + row-dim as the live disp/rowcolor
      # composition — ctx_gauge "-" returns a blank placeholder (no ANSI) so
      # the gauge column still aligns. Icon uses the shared status_icon()
      # source of truth, dim-wrapped (C_IDLE_ROW) so the resume icon carries
      # the same dim hue as the rest of the dormant row.
      local nzgauge nzdisp_colored nzglyph
      nzgauge=$(ctx_gauge "-")
      nzglyph="${C_IDLE_ROW}$(status_icon dormant)${C_RESET}"
      printf -v nzdisp '%-4s %-10.10s │ %-20.20s │ %-20.20s │ %-4s' "-" "-" "$nname" "(resume)" "$ndact"
      nzdisp_colored="${C_IDLE_ROW}${nzdisp}${C_RESET}"
      rows="${rows}${nzglyph}	-	${nname}	(resume)	${ndact}	5	RESUME|${nsid}|${ncwd}	-	-	${ncwd}	${nsid}	${nmt}	${nzglyph} ${nzgauge} ${nzdisp_colored}
"
      dcount=$((dcount+1)); [[ $dcount -ge 20 ]] && break
    done < <(tail -r "$NAMES_FILE" 2>/dev/null)          # newest first
  fi

  # Sort mode (strip trailing blank line first). Default = status priority
  # (col 6 asc: waiting first) then most-recent activity (col 12 epoch desc).
  local sortargs
  case "$mode" in
    ctx)      sortargs="-k2,2rn" ;;          # context % desc (field 2; sort -n reads the leading number)
    activity) sortargs="-k12,12rn" ;;        # most-recent activity first (epoch field 12)
    project)  sortargs="-k3,3" ;;            # project name A-Z (field 3)
    *)        sortargs="-k6,6n -k12,12rn" ;; # status priority then recent (default)
  esac
  # Remote rows are one group of their own in every mode, so a batch of remote jobs
  # never pushes local sessions down: after all local rows, except in status mode,
  # where the dormant rows (sortkey 5) stay last.
  local sorted remotes
  sorted=$(printf '%s' "$rows" | grep -v '^$' | sort -t$'\t' $sortargs) || true
  remotes=$(remote_rows | sort -t$'\t' $sortargs) || true
  case "$mode" in
    ctx|activity|project) printf '%s\n' "$sorted" "$remotes" ;;
    *) printf '%s\n' "$sorted" | awk -F'\t' '$6!=5'
       printf '%s\n' "$remotes"
       printf '%s\n' "$sorted" | awk -F'\t' '$6==5' ;;
  esac | grep -v '^$'
}

# ── slept-list lock ──────────────────────────────────────────────────────────
# mkdir is atomic, so NAMES_LOCK serialises the x append and the X rewrite.
# names_lock [attempts=20]: ~0.1 s per attempt; a lock dir older than 10 s is
# treated as stale (crashed holder) and broken. Returns 1 when out of attempts.
names_lock() {
  local tries="${1:-20}" i mt now
  for (( i=0; i<tries; i++ )); do
    mkdir "$NAMES_LOCK" 2>/dev/null && return 0
    mt=$(stat -f %m "$NAMES_LOCK" 2>/dev/null || stat -c %Y "$NAMES_LOCK" 2>/dev/null || echo "")
    now=$(date +%s)
    if [[ "$mt" =~ ^[0-9]+$ ]] && (( now - mt > 10 )); then
      rmdir "$NAMES_LOCK" 2>/dev/null || true
      continue
    fi
    sleep 0.1
  done
  return 1
}
names_unlock() { rmdir "$NAMES_LOCK" 2>/dev/null || true; }

# list_new_projects: registry projects with no live or dormant row. A project
# counts as open when a row cwd equals its path or lies under it (path + "/").
# Emits the same 13-field rows as enumerate_sessions, sortkey 6, jump NEW|name|path.
list_new_projects() {
  [[ -f "$REGISTRY_FILE" ]] || return 0
  local existing cwds="" c name path glyph gauge disp disp_colored out=""
  existing=$(enumerate_sessions status) || true   # no live/dormant sessions must not abort under set -e
  while IFS=$'\t' read -r _ _ _ _ _ _ _ _ _ c _; do
    [[ -n "$c" ]] || continue
    while [[ "$c" == */ && "$c" != "/" ]]; do c="${c%/}"; done
    cwds="${cwds}${c}"$'\n'
  done <<< "$existing"
  cwds=$'\n'"$cwds"
  glyph="${C_DIM}$(status_icon new)${C_RESET}"
  gauge=$(ctx_gauge "-")
  while IFS=$'\t' read -r name path || [[ -n "$name" ]]; do
    [[ -n "$name" && -n "$path" ]] || continue
    case "$name$path" in *"|"*|*$'\r'*) continue ;; esac
    case "$name" in *.*|*:*) continue ;; esac   # tmux parses . and : in targets, even with =
    [[ "$name" == -* ]] && continue
    [[ "$path" == /* ]] || continue
    while [[ "$path" == */ && "$path" != "/" ]]; do path="${path%/}"; done
    [[ -d "$path" ]] || continue
    [[ "$cwds" == *$'\n'"$path"$'\n'* ]] && continue
    [[ "$cwds" == *$'\n'"$path"/* ]] && continue
    printf -v disp '%-4s %-10.10s │ %-20.20s │ %-20.20s │ %-4s' "-" "-" "$name" "(new)" "-"
    disp_colored="${C_DIM}${disp}${C_RESET}"
    out="${out}${glyph}	-	${name}	(new)	-	6	NEW|${name}|${path}	-	-	${path}	-	0	${glyph} ${gauge} ${disp_colored}
"
  done < "$REGISTRY_FILE"
  printf '%s' "$out" | grep -v '^$' | sort -t$'\t' -k3,3 || true
}

new_label() {
  local n
  if [[ ! -f "$REGISTRY_FILE" ]]; then
    printf ' no registry at %s (set CLAUDE_DASH_REGISTRY) ' "$REGISTRY_FILE"
    return 0
  fi
  n=$(list_new_projects | grep -c . || true)
  if [[ "${n:-0}" -eq 0 ]]; then printf ' all registry projects are open '
  else printf ' new: %s projects not running ' "$n"; fi
  [[ -n "$CPROJ" ]] || printf -- '- no cproj found, opening with plain tmux '
}

# id_preview: preview pane of the i screen. Finds the first UUID in the typed or
# pasted text and describes that conversation: project, last activity, first
# prompt, and whether it is running right now. Pure read.
id_preview() {
  local sid tf cwd first when running=0 f pid
  sid=$(printf '%s' "$1" | grep -oE "$UUID_RE" | head -1 || true)
  if [[ -z "$sid" ]]; then
    printf '%s\n' "${C_DIM}Waiting for a session ID ...${C_RESET}" "" \
      "${C_DIM}It looks like  be2b0b01-c816-406c-b31e-7a9e224e56c0${C_RESET}" \
      "${C_DIM}Find it in a resume command, or in Claude via /status.${C_RESET}"
    return 0
  fi
  tf=$(ls "$PROJECTS_DIR"/*/"$sid".jsonl 2>/dev/null | head -1 || true)
  if [[ -z "$tf" ]]; then
    printf '%s\n' "${C_WAIT}No conversation with this ID on this machine.${C_RESET}" "" "${C_DIM}$sid${C_RESET}"
    return 0
  fi
  cwd=$(grep -m1 -o '"cwd":"[^"]*"' "$tf" | sed 's/^"cwd":"//; s/"$//' || true)
  # Last thing asked (Claude records it as a last-prompt line): easier to recognise
  # than the first message, which is often an injected skill body.
  first=$(grep '"type":"last-prompt"' "$tf" | tail -1 | jq -r '.lastPrompt // empty' 2>/dev/null \
          | tr '\n' ' ' | cut -c1-240 || true)
  when=$(stat -f '%Sm' -t '%Y-%m-%d %H:%M' "$tf")
  for f in "$SESSIONS_DIR"/*.json; do
    [[ -e "$f" ]] && grep -q "\"sessionId\":\"$sid\"" "$f" || continue
    pid=$(sed -n 's/.*"pid":\([0-9]*\).*/\1/p' "$f")
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then running=1; break; fi
  done
  printf '%s\n' "${C_SHELL}Found it${C_RESET}" ""
  printf '%s  %s\n' "${C_DIM}Project${C_RESET}" "${cwd##*/}   ${C_DIM}${cwd}${C_RESET}"
  printf '%s  %s\n' "${C_DIM}Last   ${C_RESET}" "$when"
  printf '%s  %s\n' "${C_DIM}Asked  ${C_RESET}" "${first:-(no prompt recorded)}"
  echo
  if [[ "$running" == 1 ]]; then
    printf '%s\n' "${C_BUSY}Running now.${C_RESET} Enter jumps to it."
  else
    printf '%s\n' "${C_IDLE_ROW}Not running.${C_RESET} Enter resumes it in a tmux session for its project."
  fi
}

# forget_session: X on a dormant row removes every slept-list line for its
# sessionId (temp file + mv under the lock). Transcripts are never touched.
forget_session() {
  local line="$1" jump sid tmp mode
  jump=$(printf '%s' "$line" | cut -f7)
  if [[ "$jump" == REMOTE\|* ]]; then printf ' remote row: Enter attaches '; return 0; fi
  if [[ "$jump" != RESUME\|* ]]; then printf ' X forgets dormant rows only '; return 0; fi
  sid=$(printf '%s' "$line" | cut -f11)
  if [[ -z "$sid" || "$sid" == "-" || ! "$sid" =~ ^[A-Za-z0-9-]+$ || ! -f "$NAMES_FILE" ]]; then
    printf ' nothing to forget '; return 0
  fi
  if ! names_lock; then printf ' slept list busy, try again '; return 0; fi
  if ! awk -F'\t' -v s="$sid" '$1==s{f=1} END{exit f?0:1}' "$NAMES_FILE"; then
    names_unlock; printf ' nothing to forget '; return 0
  fi
  tmp=$(mktemp "${NAMES_FILE}.XXXXXX") || { names_unlock; printf ' could not forget '; return 0; }
  mode=$(stat -f '%Lp' "$NAMES_FILE" 2>/dev/null || stat -c '%a' "$NAMES_FILE" 2>/dev/null || true)
  [[ -n "$mode" ]] && { chmod "$mode" "$tmp" 2>/dev/null || true; }
  if awk -F'\t' -v s="$sid" '$1 != s' "$NAMES_FILE" > "$tmp" && mv -f "$tmp" "$NAMES_FILE"; then
    names_unlock
    printf ' forgot: %s (transcript untouched) ' "${sid:0:8}"
  else
    rm -f "$tmp"; names_unlock
    printf ' could not forget '
  fi
}

# ── preview helper ────────────────────────────────────────────────────────────

preview_session() {
  local line="$1"
  local glyph ctx proj target lastact sortkey jump waiting pid cwd sid
  IFS=$'\t' read -r glyph ctx proj target lastact sortkey jump waiting pid cwd sid actepoch <<< "$line"
  if [[ "$jump" == REMOTE\|* ]]; then
    printf 'remote session %s\nrunner %s, last activity %s\nEnter attaches in a new tmux window.\n' "$proj" "$target" "$lastact"
    return 0
  fi
  local fresh
  fresh=$(printf '%s' "$line" | cut -f14)

  # Blocked row: no session to describe, so show what the pane is showing.
  if [[ "$fresh" == BLOCKED ]]; then
    echo "Status:     ${C_WAIT}$(status_icon blocked) blocked: ${waiting}${C_RESET}"
    echo "Pane:       $target"
    echo "CWD:        $cwd"
    echo
    echo "claude runs in this pane but has not started a session."
    echo "It is waiting on the prompt below."
    echo "Enter jumps there. x closes the tmux session."
    echo "── pane ──"
    tmux capture-pane -p -t "$target" 2>/dev/null | grep -v '^[[:space:]]*$' | tail -20 || true
    return 0
  fi

  # status_color matches the row's status hue (D-PREVIEW: color-matched Status
  # line). glyph_plain uses the same status_icon() source of truth as the
  # list row, so the preview Status line mirrors the list icon exactly.
  local status_word glyph_plain status_color
  case "$sortkey" in
    -1) status_word="blocked" ; glyph_plain=$(status_icon blocked) ; status_color="$C_WAIT" ;;
    0) status_word="waiting" ; glyph_plain=$(status_icon waiting) ; status_color="$C_WAIT"  ;;
    1) status_word="busy"    ; glyph_plain=$(status_icon busy)    ; status_color="$C_BUSY"  ;;
    2) status_word="bg-shell (live, has a background shell)" ; glyph_plain=$(status_icon shell) ; status_color="$C_SHELL" ;;
    3) status_word="idle"    ; glyph_plain=$(status_icon idle)    ; status_color="$C_IDLE"  ;;
    6) status_word="not started - Enter opens it (cproj if on PATH)" ; glyph_plain=$(status_icon new) ; status_color="$C_DIM" ;;
    5) status_word="dormant — press Enter to resume (claude --resume)" ; glyph_plain=$(status_icon dormant) ; status_color="$C_DIM"  ;;
    *) status_word="unknown" ; glyph_plain=$(status_icon "")      ; status_color="$C_RESET" ;;
  esac

  local slug tf model_id preview_usage_line
  slug="${cwd//\//-}"
  tf=""
  [[ "$sid" == "-" ]] || tf=$(transcript_file "$cwd" "$sid")

  # DAEMON-MERGE enrichment: field 11 (sid) / field 9 (pid) on a merged row
  # are the BG job's own — surface its daemon job name (session json is keyed
  # by pid, not sid). No field-count change; read-only lookup. Also read
  # .jobId here: bg rows resolve their transcript by jobId (socket + jsonl
  # are jobId-prefixed, not sessionId-named — sessionId can diverge from
  # jobId on current CC builds), so recompute tf BEFORE the model-id read.
  local job_name="" job_kind="" job_id=""
  if [[ -f "$SESSIONS_DIR/$pid.json" ]]; then
    IFS=$'\t' read -r job_name job_kind job_id < <(jq -r '[(.name // ""), (.kind // ""), (.jobId // "")] | @tsv' "$SESSIONS_DIR/$pid.json" 2>/dev/null)
    [[ "$job_kind" == "bg" ]] || job_name=""
  fi
  if [[ "$job_kind" == "bg" && -n "$job_id" ]]; then
    tf=$(transcript_file "$cwd" "$job_id")
  fi

  model_id=""
  if [[ -f "$tf" ]]; then
    preview_usage_line=$(mainchain_usage_line "$tf")
    if [[ -n "$preview_usage_line" ]]; then
      model_id=$(printf '%s\n' "$preview_usage_line" | jq -r '.message.model // ""' 2>/dev/null)
    fi
  fi

  # D-PREVIEW: grouped identity / state blocks, rules between, color-matched
  # Status line. Same data reads/lookups as before — labels only reorganized.
  local rule
  rule=$'\033[2m'"────────────────────"$'\033[0m'

  echo "Session:    $sid"
  [[ -n "$job_name" ]] && echo "Job:        $job_name"
  echo "$rule"
  echo "Status:     ${status_color}${glyph_plain} ${status_word}${C_RESET}"
  echo "WaitingFor: $waiting"
  echo "Context:    $ctx"
  echo "Model:      $(model_label "$model_id")"
  echo "Pane:       $target"
  echo "LastAct:    $lastact"
  echo "CWD:        $cwd"
  echo "PID:        $pid"
  local sver=""
  [[ -f "$SESSIONS_DIR/$pid.json" ]] && sver=$(jq -r '.version // empty' "$SESSIONS_DIR/$pid.json" 2>/dev/null || true)
  [[ -n "$sver" ]] && echo "Version:    $sver"
  echo "$rule"

  # Is this the conversation you expect? Field 14 is fresh_check's verdict; the
  # recap and the last prompt are what claude itself recorded in the transcript.
  if [[ "$fresh" == STALE\|* ]]; then
    local n_sid n_epoch n_when
    IFS='|' read -r _ n_sid n_epoch <<< "$fresh"
    n_when=$(date -r "$n_epoch" '+%Y-%m-%d %H:%M' 2>/dev/null || date -d "@$n_epoch" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "?")
    echo "${C_BUSY}Newest:     no. This project has a newer conversation:${C_RESET}"
    echo "            ${n_sid:0:8}, last active $n_when"
    echo "            L switches this pane to it."
  elif [[ "$fresh" == OK ]]; then
    echo "Newest:     yes"
  fi
  if [[ -f "$tf" ]]; then
    local recap asked
    recap=$(grep '"subtype":"away_summary"' "$tf" 2>/dev/null | tail -1 | jq -r '.content // empty' 2>/dev/null | tr '\n' ' ' | cut -c1-400 || true)
    asked=$(grep '"type":"last-prompt"' "$tf" 2>/dev/null | tail -1 | jq -r '.lastPrompt // empty' 2>/dev/null | tr '\n' ' ' | cut -c1-200 || true)
    [[ -n "$recap" ]] && echo "Recap:      $recap"
    [[ -n "$asked" ]] && echo "Asked:      $asked"
  fi
  echo "$rule"

  if [[ -f "$tf" ]]; then
    echo "── transcript tail ──"
    # Newest-first, last ~12 REAL user/assistant text messages. Confirmed
    # entry shapes: type=="user" content is a string OR an array whose
    # blocks may be tool_result (no text, skipped); type=="assistant"
    # content is an array whose first text block may follow thinking/
    # tool_use blocks. Junk entries (message==null: attachment,
    # custom-title, file-history-snapshot, last-prompt, mode,
    # permission-mode, system) are filtered by the type select. head -12
    # closes the pipe early (SIGPIPE upstream), so this avoids a full-file
    # forward scan despite no line-count pre-limit.
    tail -r "$tf" 2>/dev/null | jq -r '
      select(.type=="user" or .type=="assistant")
      | .message.content as $c
      | ( if   ($c|type)=="string" then $c
          elif ($c|type)=="array"  then ([ $c[] | select(.type=="text") | .text ] | first)
          else empty end ) as $t
      | select($t != null and ($t|type=="string") and ($t|length) > 0)
      | "\(.type): \($t[0:200])"
    ' 2>/dev/null | head -12 || true
  fi
}

# Sleep/quit a live session: kill its tmux session (frees the RAM; the
# conversation persists and reappears as a dormant 'z' row, resumable).
# Prints a one-line status used as the fzf border label (instant feedback).
# No-op (with an explanatory label) on dormant rows, unmapped rows, and on the
# session the dashboard itself is attached to.
kill_session() {
  local line="$1" jump sess cur sid cwd lockmsg=""
  jump=$(printf '%s' "$line" | cut -f7)
  if [[ "$jump" == REMOTE\|* ]]; then printf ' remote row: Enter attaches '; return 0; fi
  if [[ "$jump" == NEW\|* ]]; then printf ' new row: press Enter to open '; return 0; fi
  if [[ "$jump" == RESUME\|* ]]; then printf ' z row — press Enter to resume (x only sleeps live) '; return 0; fi
  if [[ "$jump" == "-" || -z "$jump" ]]; then printf ' no tmux pane — nothing to sleep '; return 0; fi
  IFS='|' read -r sess _ _ <<< "$jump"
  [[ -z "$sess" ]] && { printf ' nothing to sleep '; return 0; }
  cur=$(tmux display-message -p '#{session_name}' 2>/dev/null || true)
  if [[ -n "$cur" && "$sess" == "$cur" ]]; then printf ' cannot sleep the current session (%s) ' "$sess"; return 0; fi
  if tmux kill-session -t "$sess" 2>/dev/null; then
    # Record sessionId -> tmux name -> cwd: the dormant 'z' list is built from this.
    sid=$(printf '%s' "$line" | cut -f11)
    cwd=$(printf '%s' "$line" | cut -f10)
    # Blocked row: claude never got as far as a session, so nothing to park.
    if [[ "$sid" == "-" ]]; then printf ' closed: %s ' "$sess"; return 0; fi
    # claude writes the transcript on the first message; a session that never
    # had one has nothing to resume, so it gets no dormant row.
    if [[ -n "$sid" && ! -f "$PROJECTS_DIR/${cwd//\//-}/$sid.jsonl" ]]; then
      printf ' closed: %s (no conversation yet, reopen with n) ' "$sess"; return 0
    fi
    if [[ -n "$sid" ]]; then
      if names_lock 130; then
        printf '%s\t%s\t%s\n' "$sid" "$sess" "$cwd" >> "$NAMES_FILE" 2>/dev/null || true
        names_unlock
      else
        printf '%s\t%s\t%s\n' "$sid" "$sess" "$cwd" >> "$NAMES_FILE" 2>/dev/null || true
        lockmsg=" (slept-list lock busy)"
      fi
    fi
    printf ' slept: %s (now a z row)%s ' "$sess" "$lockmsg"
  else printf ' could not sleep %s ' "$sess"; fi
}

# doctor_check: READ-ONLY diagnostic against the LIVE session set. Mirrors
# enumerate PASS-1 liveness logic (pid alive via `ps -p`, skip --bg-spare on
# cmdline). Never mutates anything (no tmux new/kill/send-keys, no writes
# beyond the pre-existing TTY_MAP_FILE the top-level pane-map build already
# created). Prints one line per check plus a `PASS:n WARN:n FAIL:n` summary.
doctor_check() {
  local GRN=$'\033[1;32m'
  local pass_n=0 warn_n=0 fail_n=0
  _pass() { pass_n=$((pass_n+1)); printf '%s✓%s %s\n' "$GRN" "$C_RESET" "$1"; }
  _warn() { warn_n=$((warn_n+1)); printf '%s!%s %s\n' "$C_BUSY" "$C_RESET" "$1"; }
  _fail() { fail_n=$((fail_n+1)); printf '%s✗%s %s\n' "$C_WAIT" "$C_RESET" "$1"; }

  echo "── claude-dash --doctor (read-only) ──"
  shopt -s nullglob

  # Collect live, non-spare records — same PASS-1 filter as enumerate_sessions.
  local -a D_KIND=() D_SID=() D_PID=() D_CWD=() D_JOBID=() D_JSON=()
  local f fields pid sess_status waiting_for cwd sid updated_at kind jobid cmdline
  for f in "$SESSIONS_DIR"/*.json; do
    [[ -f "$f" ]] || continue
    fields=$(jq -r '[.pid//"", (.status//"idle"), (.waitingFor//"-"), (.cwd//""), (.sessionId//""), (.updatedAt//0), (.kind // "interactive"), (.jobId // "")] | @tsv' "$f" 2>/dev/null) || continue
    IFS=$'\t' read -r pid sess_status waiting_for cwd sid updated_at kind jobid <<< "$fields"
    [[ -z "$pid" ]] && continue
    ps -p "$pid" -o pid= >/dev/null 2>&1 || continue
    cmdline=$(ps -o command= -p "$pid" 2>/dev/null || true)
    [[ "$cmdline" == *--bg-spare* ]] && continue
    D_KIND+=("$kind"); D_SID+=("$sid"); D_PID+=("$pid"); D_CWD+=("$cwd"); D_JOBID+=("$jobid"); D_JSON+=("$f")
  done

  # 1. CC version — read off a live session json; fall back to `claude --version`.
  local cc_version=""
  if [[ ${#D_JSON[@]} -gt 0 ]]; then
    cc_version=$(jq -r '.version // empty' "${D_JSON[0]}" 2>/dev/null) || true
  fi
  [[ -z "$cc_version" ]] && { cc_version=$(claude --version 2>/dev/null | head -1) || true; }
  if [[ -n "$cc_version" ]]; then
    _pass "CC version: $cc_version (assumptions validated against 2.1.202)"
  else
    _warn "CC version: could not determine (assumptions validated against 2.1.202)"
  fi

  # 2. Daemon instance dir(s) — exactly 1 expected; >1 ambiguates the
  # interactive->bg instance fallback used by DAEMON-MERGE.
  local -a inst_dirs=()
  local _d
  for _d in /tmp/cc-daemon-"$(id -u)"/*/; do
    _d="${_d%/}"
    inst_dirs+=("${_d##*/}")
  done
  if [[ ${#inst_dirs[@]} -eq 1 ]]; then
    _pass "Daemon instance dir(s): 1 (${inst_dirs[0]})"
  else
    _warn "Daemon instance dir(s): ${#inst_dirs[@]} (0 = no daemon running; >1 ambiguates interactive->bg fallback correlation)"
  fi

  # 3. Per live kind==bg: jobId present? socket resolvable? transcript resolvable?
  local i any_bg=0
  for (( i=0; i<${#D_KIND[@]}; i++ )); do
    [[ "${D_KIND[$i]}" == "bg" ]] || continue
    any_bg=1
    local bjob="${D_JOBID[$i]}" bcwd="${D_CWD[$i]}" bmiss=""
    if [[ -z "$bjob" ]]; then
      _fail "bg pid ${D_PID[$i]}: jobId MISSING"
      continue
    fi
    local bsock="" _s
    for _s in /tmp/cc-daemon-"$(id -u)"/*/pty/"$bjob"*.sock; do [[ -e "$_s" ]] && bsock=1 && break; done
    [[ -z "$bsock" ]] && bmiss="socket"
    local btf
    btf=$(transcript_file "$bcwd" "$bjob")
    [[ -z "$btf" ]] && bmiss="${bmiss:+$bmiss, }transcript"
    if [[ -n "$bmiss" ]]; then
      _fail "bg $bjob: $bmiss MISSING"
    else
      _pass "bg $bjob: jobId + socket + transcript resolved"
    fi
  done
  [[ "$any_bg" -eq 0 ]] && _pass "bg jobs: none live (nothing to check)"

  # 4. Per live kind==interactive: tty resolvable to a tmux pane?
  local any_ia=0
  for (( i=0; i<${#D_KIND[@]}; i++ )); do
    [[ "${D_KIND[$i]}" == "interactive" ]] || continue
    any_ia=1
    local raw_tty tty pane_info
    raw_tty=$(ps -o tty= -p "${D_PID[$i]}" 2>/dev/null | tr -d ' ') || raw_tty=""
    tty="${raw_tty##*/}"
    pane_info=$(pane_lookup "$tty" "$TTY_MAP_FILE")
    if [[ -n "$pane_info" ]]; then
      _pass "interactive pid ${D_PID[$i]} (tty $tty): pane resolved ($pane_info)"
    elif [[ "$(jq -r '.entrypoint // ""' "${D_JSON[$i]}" 2>/dev/null)" == "claude-desktop" ]]; then
      _pass "interactive pid ${D_PID[$i]}: Claude Desktop app session (no tmux pane expected)"
    else
      _fail "interactive pid ${D_PID[$i]} (tty $tty): pane NOT resolved"
    fi
  done
  [[ "$any_ia" -eq 0 ]] && _pass "interactive sessions: none live (nothing to check)"

  # 5. Merge sanity — tally DAEMON-MERGE target-marker outcomes among bg rows
  # (bg_total from check 3) against a live enumerate pass. Ideal: every bg
  # job with exactly one same-key interactive merges 1:1 (merged==bg_total).
  local bg_total=0
  for (( i=0; i<${#D_KIND[@]}; i++ )); do [[ "${D_KIND[$i]}" == "bg" ]] && bg_total=$((bg_total+1)); done
  local list_out t4_col detached=0 unlinked=0 ambiguous=0 merged=0
  list_out=$(enumerate_sessions status) || true
  t4_col=$(printf '%s\n' "$list_out" | cut -f4)
  detached=$(printf '%s\n' "$t4_col" | grep -cx 'detached' || true)
  unlinked=$(printf '%s\n' "$t4_col" | grep -cx 'unlinked?' || true)
  ambiguous=$(printf '%s\n' "$t4_col" | grep -cx 'ambiguous?' || true)
  merged=$(( bg_total - detached - unlinked - ambiguous ))
  (( merged < 0 )) && merged=0
  if [[ "$unlinked" -gt 0 ]]; then
    _fail "merge tally: bg_total=$bg_total merged=$merged detached=$detached unlinked?=$unlinked ambiguous?=$ambiguous"
  elif [[ "$ambiguous" -gt 0 ]]; then
    _warn "merge tally: bg_total=$bg_total merged=$merged detached=$detached unlinked?=$unlinked ambiguous?=$ambiguous"
  else
    _pass "merge tally: bg_total=$bg_total merged=$merged detached=$detached unlinked?=$unlinked ambiguous?=$ambiguous"
  fi

  # 6. Session-json schema probe — kind/sessionId present on any live sample;
  # jobId is only checked on a kind==bg sample — by design, interactive
  # session json carries no jobId key at all (confirmed against a live
  # interactive record), so requiring it there would be a false FAIL, not a
  # real schema break. Prefer a bg sample when one is live so all three
  # fields (the class that broke in un0/f5v) get checked in one pass.
  if [[ ${#D_JSON[@]} -gt 0 ]]; then
    local sample="" si
    for (( si=0; si<${#D_KIND[@]}; si++ )); do
      if [[ "${D_KIND[$si]}" == "bg" ]]; then sample="${D_JSON[$si]}"; break; fi
    done
    [[ -z "$sample" ]] && sample="${D_JSON[0]}"
    local sample_kind missing_fields="" has_kind has_jobid has_sid
    sample_kind=$(jq -r '.kind // "interactive"' "$sample" 2>/dev/null) || true
    has_kind=$(jq -r 'has("kind")' "$sample" 2>/dev/null) || true
    has_sid=$(jq -r 'has("sessionId")' "$sample" 2>/dev/null) || true
    [[ "$has_kind" != "true" ]] && missing_fields="${missing_fields}kind "
    [[ "$has_sid" != "true" ]] && missing_fields="${missing_fields}sessionId "
    if [[ "$sample_kind" == "bg" ]]; then
      has_jobid=$(jq -r 'has("jobId")' "$sample" 2>/dev/null) || true
      [[ "$has_jobid" != "true" ]] && missing_fields="${missing_fields}jobId "
    fi
    if [[ -n "$missing_fields" ]]; then
      _fail "session-json schema: missing field(s): $missing_fields(sample: $(basename "$sample"), kind=$sample_kind)"
    else
      _pass "session-json schema: kind/sessionId$([[ "$sample_kind" == "bg" ]] && echo "/jobId") present (sample: $(basename "$sample"), kind=$sample_kind)"
    fi
  else
    _warn "session-json schema: no live session json to sample"
  fi

  echo "── PASS:$pass_n WARN:$warn_n FAIL:$fail_n ──"
}

# ── responsive header ────────────────────────────────────────────────────────

# pack_groups: GROUP_VIS[i] / GROUP_REND[i] are parallel arrays — VIS is the
# plain (no-ANSI) text used for width math, REND is the ANSI-colored text
# actually emitted. Greedily packs groups into lines <= $cols (visible width),
# joining with a 3-space separator; a line break happens BEFORE a group that
# would overflow (never mid-group, never truncated). Echoes the packed block.
pack_groups() {
  local sep="   " out="" cur="" cur_vis=0 i gvis grend newvis
  for (( i=0; i<${#GROUP_VIS[@]}; i++ )); do
    gvis="${GROUP_VIS[$i]}"; grend="${GROUP_REND[$i]}"
    if [[ -z "$cur" ]]; then
      cur="$grend"; cur_vis=${#gvis}
    else
      newvis=$(( cur_vis + ${#sep} + ${#gvis} ))
      if (( newvis <= cols )); then
        cur="${cur}${sep}${grend}"; cur_vis=$newvis
      else
        out="${out}${cur}"$'\n'
        cur="$grend"; cur_vis=${#gvis}
      fi
    fi
  done
  [[ -n "$cur" ]] && out="${out}${cur}"
  printf '%s' "$out"
}

# build_header: width-aware header assembly. Sets globals COLHDR and HEADER.
# Header is built ONCE at launch, so it reflows on relaunch/refresh (r/s/c/t/p
# binds), NOT on live terminal resize — acceptable: the complaint is small
# windows truncating at open, not live reflow. CLAUDE_DASH_COLS is a
# test/override hook (see --print-header dispatch); real launches fall back
# to `tput cols` then 80.
build_header() {
  # Width source: `tput cols` returns a useless 80 inside a tmux display-popup
  # (measured: tput=80 while the popup was really 169 cols wide), so prefer
  # `stty size </dev/tty`, which reads the actual pty geometry. Fall back to
  # tput then 80. CLAUDE_DASH_COLS overrides everything (test/debug hook).
  local raw_cols="${CLAUDE_DASH_COLS:-}"
  if [[ -z "$raw_cols" ]]; then
    raw_cols=$({ stty size </dev/tty; } 2>/dev/null | awk '{print $2}') || true
    [[ "$raw_cols" =~ ^[0-9]+$ ]] || raw_cols=$(tput cols 2>/dev/null || echo 80)
  fi
  [[ "$raw_cols" =~ ^[0-9]+$ ]] || raw_cols=80

  # The fzf --header renders ONLY in the left list pane; the preview pane takes
  # PREVIEW_PCT of the width on the right (see --preview-window=right:45% below),
  # plus ~4 cols of rounded-border + border-left + gutter. The legend wrap budget
  # must exclude that — measuring against the full popup width lets a legend
  # "fit" the popup yet still get truncated inside the narrower list pane.
  # Keep PREVIEW_PCT in sync with the --preview-window=right:NN% flag below.
  local PREVIEW_PCT=45
  cols=$(( raw_cols * (100 - PREVIEW_PCT) / 100 - 4 ))
  (( cols < 24 )) && cols=24

  # Column header padded to the same widths as the display field (see
  # enumerate). Leading %-4s accounts for the field-13 prefix:
  # glyph(1)+space(1)+gauge(1)+space(1) — gauge has a separating space before
  # the CTX% number (reads "▁ 19%" per D-GAUGE), hence 4 not 3 cols. │
  # separators mirror disp/nzdisp exactly (MODEL|PROJECT, PROJECT|TARGET, TARGET|LAST).
  # NOT wrapped — it's the data column ruler and stays one line.
  printf -v COLHDR '%-4s%-4s %-10s │ %-20s │ %-20s │ %s' '' 'CTX%' 'MODEL' 'PROJECT' 'TARGET' 'LAST'

  # Icon legend groups: status_icon glyphs, each colored with its status hue.
  GROUP_VIS=(); GROUP_REND=()
  GROUP_VIS+=("$(status_icon waiting) wait");   GROUP_REND+=("${C_WAIT}$(status_icon waiting)${C_RESET} wait")
  GROUP_VIS+=("$(status_icon busy) busy");      GROUP_REND+=("${C_BUSY}$(status_icon busy)${C_RESET} busy")
  GROUP_VIS+=("$(status_icon shell) bg-shell"); GROUP_REND+=("${C_SHELL}$(status_icon shell)${C_RESET} bg-shell")
  GROUP_VIS+=("$(status_icon idle) idle");      GROUP_REND+=("${C_IDLE}$(status_icon idle)${C_RESET} idle")
  GROUP_VIS+=("$(status_icon dormant) resume"); GROUP_REND+=("${C_DIM}$(status_icon dormant)${C_RESET} resume")
  GROUP_VIS+=("(app) Claude Desktop app");      GROUP_REND+=("${C_DIM}(app)${C_RESET} Claude Desktop app")
  GROUP_VIS+=("$(status_icon blocked) blocked"); GROUP_REND+=("${C_WAIT}$(status_icon blocked)${C_RESET} blocked")
  # Age of the session map a restore after a reboot would use (written by
  # claude-tmux-continuity). Shown only when that file exists.
  if [[ -f "$SNAPSHOT_FILE" ]]; then
    local smt sage snow
    smt=$(stat -f %m "$SNAPSHOT_FILE" 2>/dev/null || stat -c %Y "$SNAPSHOT_FILE" 2>/dev/null || echo "")
    if [[ "$smt" =~ ^[0-9]+$ ]]; then
      snow=$(date +%s); sage=$(_NOW=$snow elapsed_human "$smt")
      if (( snow - smt > SNAPSHOT_STALE )); then
        GROUP_VIS+=("restore map ${sage} old");      GROUP_REND+=("${C_WAIT}restore map ${sage} old${C_RESET}")
      else
        GROUP_VIS+=("restore map saved ${sage} ago"); GROUP_REND+=("${C_DIM}restore map saved ${sage} ago${C_RESET}")
      fi
    fi
  fi
  local icon_lines
  icon_lines=$(pack_groups)

  # Key legend groups — tightened wording (dropped the repeated "sort:"
  # prefix; terser key=action pairs). This is the authoritative key reference.
  GROUP_VIS=(); GROUP_REND=()
  GROUP_VIS+=("s status");      GROUP_REND+=("${C_DIM}s status${C_RESET}")
  GROUP_VIS+=("c ctx%");        GROUP_REND+=("${C_DIM}c ctx%${C_RESET}")
  GROUP_VIS+=("t time");        GROUP_REND+=("${C_DIM}t time${C_RESET}")
  GROUP_VIS+=("p proj");        GROUP_REND+=("${C_DIM}p proj${C_RESET}")
  GROUP_VIS+=("n new");         GROUP_REND+=("${C_DIM}n new${C_RESET}")
  GROUP_VIS+=("x sleep");       GROUP_REND+=("${C_DIM}x sleep${C_RESET}")
  GROUP_VIS+=("X forget");      GROUP_REND+=("${C_DIM}X forget${C_RESET}")
  GROUP_VIS+=("R past chats");  GROUP_REND+=("${C_DIM}R past chats${C_RESET}")
  GROUP_VIS+=("L newest chat"); GROUP_REND+=("${C_DIM}L newest chat${C_RESET}")
  GROUP_VIS+=("i by id");       GROUP_REND+=("${C_DIM}i by id${C_RESET}")
  GROUP_VIS+=("r refresh");     GROUP_REND+=("${C_DIM}r refresh${C_RESET}")
  GROUP_VIS+=("⏎ jump/resume"); GROUP_REND+=("${C_DIM}⏎ jump/resume${C_RESET}")
  local key_lines
  key_lines=$(pack_groups)

  HEADER="${icon_lines}"$'\n'"${key_lines}"$'\n'"${C_DIM}${COLHDR}${C_RESET}"
}

# ── main ──────────────────────────────────────────────────────────────────────

export -f remote_rows elapsed_human ctx_gauge context_pct last_before iso_epoch fresh_check blocked_reason status_icon model_label mainchain_usage_line transcript_file transcript_mtime pane_lookup bg_instance build_row preview_session enumerate_sessions kill_session list_new_projects new_label names_lock names_unlock forget_session doctor_check build_header pack_groups
export REMOTES_FILE REMOTE_CACHE REMOTE_STALE SESSIONS_DIR PROJECTS_DIR TTY_MAP_FILE NAMES_FILE NAMES_LOCK REGISTRY_FILE SNAPSHOT_FILE SNAPSHOT_STALE FRESH_CACHE CLAUDE_BIN UUID_RE

if [[ "${1:-}" == "--list" ]]; then
  if [[ "${2:-}" == "new" ]]; then list_new_projects; else enumerate_sessions "${2:-status}"; fi
  exit 0
fi

if [[ "${1:-}" == "--id-preview" ]]; then
  id_preview "${2:-}"
  exit 0
fi

if [[ "${1:-}" == "--newlabel" ]]; then
  new_label
  exit 0
fi

if [[ "${1:-}" == "--forget" ]]; then
  forget_session "${2:-}"
  exit 0
fi

if [[ "${1:-}" == "--preview" ]]; then
  preview_session "${2:-}"
  exit 0
fi

if [[ "${1:-}" == "--kill" ]]; then
  kill_session "${2:-}"
  exit 0
fi

if [[ "${1:-}" == "--print-header" ]]; then
  build_header
  printf '%s\n' "$HEADER"
  exit 0
fi

if [[ "${1:-}" == "--doctor" ]]; then
  doctor_check
  exit 0
fi

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

# Width-aware icon/key legend + COLHDR, packed into $HEADER (see build_header).
build_header

# D-CHROME.1: live (non-dormant) session count for the border label. Sort key
# (field 6) != 5 means not-dormant. Reload (r/s/c/t/p/x binds) doesn't re-fire
# the label — it stays at this initial count, matching fzf's reload semantics.
# Enumerate ONCE and reuse for both the count and fzf's initial list — this used
# to run the whole enumeration twice per open. Reload binds re-enumerate via --list.
rows_initial=$(enumerate_sessions status) || true   # no sessions: the grep in the pipeline exits 1; still open the (empty) list
live_count=$(printf '%s\n' "$rows_initial" | awk -F'\t' 'NF && $6!=5' | wc -l | tr -d ' ')
blocked_count=$(printf '%s\n' "$rows_initial" | awk -F'\t' '$6==-1' | wc -l | tr -d ' ')
blocked_label=""; [[ "$blocked_count" -gt 0 ]] && blocked_label=" · ${blocked_count} blocked"

# fzf pipeline — Enter accepts and returns the selected line; jump happens
# AFTER fzf exits / the popup closes (switch-client inside an open popup is flaky).
sel=$(
  { [[ -z "$rows_initial" ]] || printf '%s\n' "$rows_initial"; } \
    | fzf \
        --ansi \
        --layout=reverse \
        --no-sort \
        --delimiter=$'\t' \
        --with-nth=13 \
        --nth=13 \
        --border=rounded \
        --border-label=" claude-dash · ${live_count} sessions${blocked_label} " \
        --border-label-pos=2 \
        --color="fg:-1,bg:-1,hl:${HL},fg+:${FGP},bg+:${BGP},hl+:${HLP},header:${HDR},info:${INFO},pointer:${PTR},prompt:${PROMPT},border:${BORDER},label:${LABEL},gutter:-1" \
        --pointer='▶' \
        --prompt='filter ▸ ' \
        --info=inline \
        --header="$HEADER" \
        --preview="\"$SCRIPT_PATH\" --preview {}" \
        --preview-window=right:45%:wrap:border-left \
        --bind "r:reload(\"$SCRIPT_PATH\" --list status)" \
        --bind "s:reload(\"$SCRIPT_PATH\" --list status)" \
        --bind "c:reload(\"$SCRIPT_PATH\" --list ctx)" \
        --bind "t:reload(\"$SCRIPT_PATH\" --list activity)" \
        --bind "p:reload(\"$SCRIPT_PATH\" --list project)" \
        --bind "n:transform-border-label(\"$SCRIPT_PATH\" --newlabel)+reload(\"$SCRIPT_PATH\" --list new)" \
        --bind "x:transform-border-label(\"$SCRIPT_PATH\" --kill {})+reload(\"$SCRIPT_PATH\" --list status)" \
        --bind "X:transform-border-label(\"$SCRIPT_PATH\" --forget {})+reload(\"$SCRIPT_PATH\" --list status)" \
        --bind "R:print(PICK)+accept" \
        --bind "L:print(LATEST)+accept" \
        --bind "i:print(ID)+accept-or-print-query"
) || exit 0

[[ -z "$sel" ]] && exit 0

# R / i print PICK / ID before the row (see their binds).
action=""
if [[ "$sel" == PICK$'\n'* ]]; then action=pick; sel="${sel#PICK$'\n'}"; fi
if [[ "$sel" == LATEST$'\n'* ]]; then action=latest; sel="${sel#LATEST$'\n'}"; fi
if [[ "$sel" == ID$'\n'* || "$sel" == ID ]]; then action=id; sel="${sel#ID}"; sel="${sel#$'\n'}"; fi

# A cancelled follow-up (exit 130: Esc in a picker or prompt) reopens the list
# instead of closing the popup. Any other failure keeps its message on screen.
back_to_list() {
  if [[ "$1" != 130 ]]; then read -rsn1 -p "press any key to return to the list " _; fi
  rm -f "$TTY_MAP_FILE"   # exec skips the EXIT trap
  exec "$SCRIPT_PATH"
}

# i → resume any conversation by its Claude sessionId, even one not listed here.
# Accepts a pasted command line too: the first UUID in the text is used.
if [[ "$action" == id ]]; then
  i_text=$(printf '%s\n' "  Enter  open this conversation" \
    | fzf --ansi --disabled --layout=reverse --no-sort --info=hidden \
        --border=rounded --border-label=" claude-dash · open by session ID " --border-label-pos=2 \
        --color="fg:-1,bg:-1,hl:${HL},fg+:${FGP},bg+:${BGP},hl+:${HLP},header:${HDR},info:${INFO},pointer:${PTR},prompt:${PROMPT},border:${BORDER},label:${LABEL},gutter:-1" \
        --pointer='▶' --prompt='session ID ▸ ' \
        --header=$'Paste a Claude session ID, or a whole line that contains one.\nRunning already? You jump to it. Otherwise it resumes in its project.\nEsc = back to the list' \
        --preview="\"$SCRIPT_PATH\" --id-preview {q}" \
        --preview-window=down:55%:wrap:border-top \
        --bind 'enter:print-query') || back_to_list 130
  i_sid=$(printf '%s' "$i_text" | grep -oE "$UUID_RE" | head -1 || true)
  [[ -n "$i_sid" ]] || { rm -f "$TTY_MAP_FILE"; exec "$SCRIPT_PATH"; }
  # Already listed (live or sleeping)? Treat it like Enter on that row.
  i_row=$(enumerate_sessions status | awk -F'\t' -v s="$i_sid" '$11==s' | head -1 || true)
  rm -f "$TTY_MAP_FILE"   # last reader is done; the exec paths below skip the EXIT trap
  if [[ -n "$i_row" && "$(printf '%s' "$i_row" | cut -f7)" != "-" ]]; then
    sel="$i_row"; action=""
  else
    if [[ -n "$CPROJ" ]]; then
      "$CPROJ" resume "$i_sid" || back_to_list $?
      exit 0
    fi
    i_tf=$(ls "$PROJECTS_DIR"/*/"$i_sid".jsonl 2>/dev/null | head -1 || true)
    i_cwd=$([[ -n "$i_tf" ]] && grep -m1 -o '"cwd":"[^"]*"' "$i_tf" | sed 's/^"cwd":"//; s/"$//' || true)
    [[ -d "$i_cwd" ]] || { echo "no transcript with a usable cwd for $i_sid" >&2; back_to_list 1; }
    i_name="${i_cwd##*/}-${i_sid:0:6}"
    i_name="${i_name//[.:]/_}"   # tmux turns . and : in a session name into _; match it or the targets below miss
    tmux has-session -t "=$i_name" 2>/dev/null || {
      tmux new-session -d -s "$i_name" -c "$i_cwd" -n claude
      tmux send-keys -t "$i_name:claude" "claude --resume $i_sid" C-m
    }
    exec tmux switch-client -t "=$i_name"
  fi
fi

rm -f "$TTY_MAP_FILE"   # no reader left; the exec paths below skip the EXIT trap
jump=$(printf '%s' "$sel" | cut -f7)

# L -> switch the row's pane to the newer conversation fresh_check found, with
# `tmux respawn-pane -k`, which replaces claude without closing the pane. Only
# for an "older chat" row whose session is idle right now: a busy one would lose
# the turn in flight. The conversation it leaves stays on disk (R lists it).
if [[ "$action" == latest ]]; then
  l_fresh=$(printf '%s' "$sel" | cut -f14)
  l_pid=$(printf '%s' "$sel" | cut -f9)
  l_cwd=$(printf '%s' "$sel" | cut -f10)
  if [[ "$l_fresh" != STALE\|* ]]; then echo "This row already runs the newest conversation of its project."; back_to_list 1; fi
  if [[ "$jump" == "-" || -z "$jump" ]]; then echo "No tmux pane to switch for this row."; back_to_list 1; fi
  IFS='|' read -r _ l_sid l_epoch <<< "$l_fresh"
  IFS='|' read -r l_sess l_win l_pane <<< "$jump"
  [[ "$l_sid" =~ ^$UUID_RE$ ]] || { echo "bad session id on this row"; back_to_list 1; }
  l_status=$(jq -r '.status // ""' "$SESSIONS_DIR/$l_pid.json" 2>/dev/null || true)
  if [[ "$l_status" != idle ]]; then echo "$l_sess is ${l_status:-not idle} right now. Switch it when it is idle."; back_to_list 1; fi
  [[ -x "$CLAUDE_BIN" ]] || { echo "claude not found at $CLAUDE_BIN (set CLAUDE_DASH_CLAUDE)"; back_to_list 1; }
  l_when=$(date -r "$l_epoch" '+%Y-%m-%d %H:%M' 2>/dev/null || date -d "@$l_epoch" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "?")
  l_cur=$(printf '%s' "$sel" | cut -f11)
  printf '%s\n' "$l_sess runs an older conversation. A newer one (${l_sid:0:8}) was last active $l_when." \
    "  y  switch this pane to the newer one" "  k  keep this one and stop flagging it" "  any other key cancels"
  read -rsn1 l_ans || l_ans=""
  mkdir -p "$FRESH_CACHE" 2>/dev/null || true
  if [[ "$l_ans" == k || "$l_ans" == K ]]; then
    l_started=$(jq -r '.startedAt // 0' "$SESSIONS_DIR/$l_pid.json" 2>/dev/null || echo 0)
    : > "$FRESH_CACHE/$l_pid.$l_cur.$l_started" 2>/dev/null || true
    back_to_list 130
  fi
  [[ "$l_ans" == y || "$l_ans" == Y ]] || back_to_list 130
  # The conversation left behind must not be offered as "the newer one" next time.
  [[ "$l_cur" =~ ^$UUID_RE$ ]] && printf '%s\n' "$l_cur" >> "$FRESH_CACHE/left-behind" 2>/dev/null
  # Keep the permission flag the running session was started with.
  l_flags=""
  case "$(ps -ww -o command= -p "$l_pid" 2>/dev/null || true)" in *--dangerously-skip-permissions*) l_flags=" --dangerously-skip-permissions" ;; esac
  printf -v l_cmd 'exec %q --resume %s%s' "$CLAUDE_BIN" "$l_sid" "$l_flags"
  tmux respawn-pane -k -t "$l_sess:$l_win.$l_pane" -c "$l_cwd" "$l_cmd" || { echo "could not respawn $l_sess"; back_to_list 1; }
  exec tmux switch-client -t "=$l_sess"
fi

# R → choose a past conversation of the selected row's project and open it in its
# own tmux session. cproj (when on PATH) shows a picker scoped to that directory and
# applies its claude flags; otherwise claude's own --resume picker.
if [[ "$action" == pick ]]; then
  p_cwd=$(printf '%s' "$sel" | cut -f10)
  p_name=$(printf '%s' "$sel" | cut -f3)
  case "$jump" in RESUME\|*|NEW\|*|REMOTE\|*|-|'') ;; *) p_name="${jump%%|*}" ;; esac   # live row: its tmux session
  [[ -d "$p_cwd" ]] || { echo "no directory for this row" >&2; exit 0; }
  [[ -n "$p_name" && "$p_name" != -* ]] || p_name="${p_cwd##*/}"
  if [[ -n "$CPROJ" ]]; then
    "$CPROJ" resume "$p_name" "$p_cwd" || back_to_list $?
    exit 0
  fi
  p_name="${p_name}-pick"
  p_name="${p_name//[.:]/_}"   # tmux turns . and : in a session name into _; match it or the targets below miss
  tmux has-session -t "=$p_name" 2>/dev/null || {
    tmux new-session -d -s "$p_name" -c "$p_cwd" -n claude
    tmux send-keys -t "$p_name:claude" "claude --resume" C-m
  }
  exec tmux switch-client -t "=$p_name"
fi

# NEW row (n bind) → open the registry project now that fzf has exited. cproj
# (when on PATH) applies its own claude flags; otherwise plain tmux. Name and
# path are only ever passed as quoted argv; send-keys sends the literal "claude".
if [[ "$jump" == NEW\|* ]]; then
  IFS='|' read -r _ n_name n_path <<< "$jump"
  case "$n_name" in ls|kill|resume|cont|rc|restart|killall) echo "reserved project name: $n_name" >&2; exit 0 ;; esac
  if [[ -n "$CPROJ" ]]; then
    exec "$CPROJ" "$n_name" "$n_path"
  fi
  if tmux has-session -t "=$n_name" 2>/dev/null; then
    exec tmux switch-client -t "=$n_name"
  fi
  tmux new-session -d -s "$n_name" -c "$n_path" -n claude
  tmux send-keys -t "$n_name:claude" "claude" C-m
  exec tmux switch-client -t "$n_name"
fi

# Dormant row → resume THIS exact conversation (claude --resume <sessionId>) in a
# fresh tmux session at its cwd. Never --continue (which grabs the cwd's most-recent).
# cproj (when on PATH) applies its claude flags and opens a <name>-<id6> session
# if <name> is busy with something else.
if [[ "$jump" == RESUME\|* ]]; then
  IFS='|' read -r _ r_sid r_cwd <<< "$jump"
  r_name=$(printf '%s' "$sel" | cut -f3)   # PROJECT col = original tmux name (if recorded) else cwd basename
  [[ -n "$r_name" ]] || r_name="${r_cwd##*/}"
  if [[ -n "$CPROJ" ]]; then
    exec "$CPROJ" resume "$r_name" "$r_cwd" "$r_sid"
  fi
  r_name="${r_name//[.:]/_}"   # tmux turns . and : in a session name into _; match it or the targets below miss
  if tmux has-session -t "$r_name" 2>/dev/null; then r_name="${r_name}-${r_sid:0:6}"; fi
  tmux new-session -d -s "$r_name" -c "$r_cwd" -n claude
  tmux send-keys -t "$r_name:claude" "claude --resume $r_sid" C-m
  exec tmux switch-client -t "$r_name"
fi

# REMOTE row -> attach through the runner's attach program from the local
# remotes.tsv. Both fields are re-validated and the session is one argv element.
if [[ "$jump" == REMOTE\|* ]]; then
  IFS='|' read -r _ m_runner m_sess <<< "$jump"
  [[ "$m_runner" =~ ^[a-z0-9-]{1,20}$ && "$m_sess" =~ ^[A-Za-z0-9_.-]{1,80}$ ]] || { echo "bad remote row" >&2; exit 0; }
  m_prog=""
  if [[ -f "$REMOTES_FILE" ]]; then
    while IFS=$'\t' read -r m_n _ _ m_a || [[ -n "$m_n" ]]; do
      if [[ "$m_n" == "$m_runner" ]]; then m_prog="$m_a"; break; fi
    done < "$REMOTES_FILE"
  fi
  [[ -n "$m_prog" ]] || { echo "no attach program for runner $m_runner" >&2; exit 0; }
  read -ra m_cmd <<< "$m_prog"
  exec "${m_cmd[@]}" "$m_sess"
fi

[[ "$jump" == "-" || -z "$jump" ]] && { echo "no tmux pane for this session" >&2; exit 0; }

IFS='|' read -r j_sess j_win j_pane <<< "$jump"
tmux select-window -t "$j_sess:$j_win" \; \
     select-pane -t "$j_sess:$j_win.$j_pane" \; \
     switch-client -t "$j_sess"
