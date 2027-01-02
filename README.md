# claude-tmux-dashboard

A read-only [fzf](https://github.com/junegunn/fzf) popup — the **`claude-dash`** command — that lists every **live Claude Code session** across all your tmux sessions, so you can tell at a glance *which Claude is waiting on you, what model it's on, and how full its context is* — and jump straight to it.

Built for running many Claude Code sessions in parallel (one project per tmux session) where `tmux ls` alone doesn't tell you which one needs attention.

Companion to [claude-tmux-continuity](https://github.com/dohgren78/claude-tmux-continuity), which restores those same sessions verbatim after a reboot.

![claude-dash in action](demo.gif)

<sub>Recorded against made-up sessions: `vhs demo.tape` runs `demo/run.sh`, which builds a throwaway world under `/tmp/cdash-demo` with its own tmux server.</sub>

```text
 claude-dash · 5 sessions
────────────────────────────────────────────────────────────────────────────
 ? wait   > busy   & bg-shell   . idle   z resume   (app) Claude Desktop app
 s status   c ctx%   t time   p proj   n new   x sleep   X forget
 R past chats   i by id   r refresh   ↵ jump/resume

     CTX% MODEL      │ PROJECT              │ TARGET             │ LAST
 ? ▃ 42%  Opus 5.5   │ api-server           │ api-server:1.1     │ 35s
 > ▁ 18%  Sonnet 5.5 │ web-app              │ web-app:1.1        │ 4s
 > ▅ 71%  Opus 5.5   │ ios-client           │ ios-client:1.1     │ 11s
 & ▃ 33%  Sonnet 5.5 │ data-pipeline        │ data-pipeline:1.1  │ 2m
 . ▅ 56%  Haiku 4.5  │ infra                │ infra:1.1          │ 1h
 z   -    -          │ billing              │ (resume)           │ 1d
────────────────────────────────────────────────────────────────────────────
```

> The status column (`?` `>` `&` `.` `z` above) is shown here as ASCII. **In the terminal these are colour-coded [Nerd Font](https://www.nerdfonts.com/) icons** by default — a spinner for busy, a folder-shell for bg-shell, a dot for idle, and so on — and the CTX% gauge (`▁▃▅▇`) is graded green → amber → red. Without a Nerd Font, set `CLAUDE_DASH_ASCII=1` for exactly the ASCII glyphs above (see [Install](#install)).

Live sessions on top (jump with Enter), parked ones (`z`) below (Enter resumes the exact conversation, `x` sleeps a live one). `R` lists a project's past conversations and `i` opens any conversation by its session ID, so you can get back to work that isn't on the list. The status icon, CTX% gauge, and MODEL are colour-coded, and the whole row dims when idle so the active ones stand out.

## Install

Requires [Claude Code](https://claude.com/claude-code), `tmux`, `fzf`, and `jq`. No other dependencies — it reads Claude Code's own session/transcript files and shells out to `tmux`; there's no personal wrapper or extra service to install.

```sh
git clone https://github.com/dohgren78/claude-tmux-dashboard.git
cd claude-tmux-dashboard
./install.sh
```

`install.sh` symlinks `claude-dash.sh` into `~/.claude/bin/` and adds a `prefix + Ctrl-j` binding to `~/.tmux.conf` (idempotent — safe to re-run). Then press **`prefix` + `Ctrl-j`** inside any tmux session.

**Nerd Font (for the status icons):** the status column uses [Nerd Font](https://www.nerdfonts.com/) icons. Set your terminal font to a patched font (e.g. `JetBrainsMono Nerd Font`) so they render. If you don't use a Nerd Font, set **`CLAUDE_DASH_ASCII=1`** to get the plain ASCII glyphs (`?` `>` `&` `.` `z`) instead of empty boxes — e.g. change the tmux bind to `... -E "CLAUDE_DASH_ASCII=1 ~/.claude/bin/claude-dash.sh"`, or export it in your shell. Everything else (the gauge bars, `│` separators, colours) is standard Unicode and works in any font.

## Controls

| Key | Action |
|-----|--------|
| `Enter` | Live row → jump to its tmux pane. Dormant (`z`) row → resume that exact conversation (`claude --resume`), via `cproj resume` if a `cproj` helper is found (so it gets cproj's `claude` flags) |
| `s` | Sort by status (default: waiting → busy → bg-shell → idle, recent first within each) |
| `c` | Sort by context % (fullest first) |
| `t` | Sort by last activity (most recent first) |
| `p` | Sort by project name (A–Z) |
| `x` | Sleep the selected live session — kills its tmux session to free RAM; the conversation persists and reappears as a dormant `z` row, resumable. The border label confirms the result instantly (`slept: …`). A session with no conversation yet (e.g. just opened with `n`) is closed instead: there is nothing to resume, so it gets no `z` row and goes back to the `n` list (`closed: …`). No-op (with an explanatory label) on dormant rows, unmapped rows, and the dashboard's own session. |
| `n` | List projects from a registry file that have no live or dormant row (a session in a subdirectory counts as open). The registry defaults to `~/.config/claude-project/projects.tsv`, override with `CLAUDE_DASH_REGISTRY`; format is one `name<TAB>absolute-path` per line. `Enter` on a `+` row opens the project after the popup closes: via a `cproj` helper if one is on `PATH` (it applies its own `claude` flags), else a plain `tmux new-session` running `claude`. Rows with an unsafe name or path (`|`, tab, leading `-`, a `.` or `:` in the name, relative, or not a directory) are skipped. The border label shows the count or why the list is empty; `r`/`s` return to the session list. |
| `X` | Forget the selected dormant row for good: removes every line for that session from the slept list. The transcript stays, so `claude --resume <id>` still works. No-op (with a label) on live and new rows. |
| `R` (Shift+r) | Pick a past conversation of the selected row's project and open it in its own tmux session after the popup closes. With a `cproj` helper this runs `cproj resume <name> <dir>` (a picker scoped to that directory); otherwise a new `<name>-pick` session runs `claude --resume` and Claude's own picker. Works on live, dormant and new rows. `Esc` in the picker returns to the list. |
| `i` | Open any conversation by its Claude session ID, even one the dashboard doesn't list. A screen in the dashboard's style takes the ID, or a whole pasted command line containing one (the first UUID is used), and its preview shows the project, last activity, the last prompt and whether it's running. `Enter`: if that conversation is already in a tmux pane you jump there; otherwise it resumes through `cproj resume <id>` (or a `<dir>-<id6>` tmux session at the transcript's cwd running `claude --resume <id>`). `Esc` returns to the list. |
| `L` (Shift+l) | On a row marked `older chat`: asks, then switches that pane to the newer conversation of its project (`y`), or keeps the current one and stops flagging it (`k`). The switch uses `tmux respawn-pane -k`, keeps `--dangerously-skip-permissions` if the session had it, and only runs when the session is idle. The conversation you leave stays on disk (`R` lists it) and is not offered again. |
| `r` | Refresh |

**Optional `cproj` helper.** Nothing here requires it: without one, every action uses plain `tmux` plus `claude` / `claude --resume`. If you keep your own per-project launcher (for example one that always adds your preferred `claude` flags), name it `cproj` and the dashboard hands these actions to it:

| Dashboard action | Call |
|---|---|
| `n` → `Enter` | `cproj <name> <dir>` |
| Dormant row → `Enter` | `cproj resume <name> <dir> <sessionId>` |
| `R` | `cproj resume <name> <dir>` (expected to show its own picker) |
| `i` | `cproj resume <sessionId>` |

An exit status of `130` from the helper (cancelled picker) returns you to the list. It is looked up on `PATH`, then in `~/bin` and `~/.local/bin`, because tmux popups run with a bare `PATH`; set `CLAUDE_DASH_CPROJ` to point at it explicitly.

Because `s`/`c`/`t`/`p`/`n`/`x`/`X`/`R`/`L`/`i` are action keys they don't type-to-filter the fzf query — fine for a short list. The key legend at the top **wraps onto extra rows on narrow terminals** instead of truncating.

## Columns

- **STAT** — live status read straight from each session's state file, shown as a colour-coded [Nerd Font](https://www.nerdfonts.com/) icon (ASCII stand-in in parentheses, as used in the mockup above):
  - `?` **waiting** on you (input / permission prompt) — the one to look at first
  - `>` **busy** (Claude working)
  - `&` **bg-shell** — live session with a background shell running (Claude reports `status: "shell"`)
  - `.` **idle**
  - `!` **blocked** — a tmux pane that runs `claude` but has no session yet, because it stopped at a prompt before starting: "Trust this folder?" after a restore, a login, the `--resume` picker. Claude registers a session only once it is up, so without this row the pane would just be missing from the list. Listed first; LAST names the prompt, the preview shows the pane's screen, `Enter` jumps there and `x` closes the tmux session.
  - `z` **dormant** — a session you slept with `x`. Listed below the live ones; **Enter resumes that exact conversation** (`claude --resume <sessionId>`).
- **CTX%** — context-window fill as a colour-graded gauge bar (`▁▃▅▇`, green → amber → red) plus the number. Window-aware (÷200k, or ÷1M for 1M-window models), capped at 99%. Read from the transcript's last **main-chain** token-usage record (sub-agent usage lines are skipped so a spawned Haiku/other-model agent can't mislabel the session).
- **MODEL** — the active model, derived from the session's transcript: `claude-<family>-<major>-<minor>` ids read as `Opus 5.5`, `Sonnet 5.5`, `Haiku 4.5` and so on, so new releases need no code change.
- **PROJECT** — the project (cwd basename). Sessions running in the **Claude Desktop app** (not in tmux) get an `(app)` tag, so they don't look like a duplicate of a tmux session in the same folder. The name is cut to 14 characters to keep the tag visible.
- **TARGET** — the tmux `session:window.pane` to jump to, or `Claude Desktop` for an app session (no pane to jump to; switch to the Claude app instead). May instead show a diagnostic marker (see [Daemon-aware merge](#daemon-aware-merge)): `detached`, `unlinked?`, or `ambiguous?`.
- **LAST** — time since the last reply in the conversation. Not the transcript's modification time: resuming a conversation appends bookkeeping lines, so after a restore every session would read as active just now.
- **Notes after LAST:**
  - `older chat` — when this session started, another interactive conversation of the same project had been active more recently. That is what a restore from an out-of-date session map looks like. The preview names the newer conversation and `L` switches to it. Conversations that are live in another session, that you slept with `x` or left with `L`, and headless `claude -p` runs don't count. Resuming an older conversation on purpose (`R`, `i`) also gets the note; `L` then `k` clears it.
  - `v2.1.x` — the session runs a different Claude Code build than the one installed (read off the `claude` launcher symlink), so it has not been restarted since the last update.

The preview also says whether the conversation is the newest of its project, and shows Claude's own recap and the last prompt, so you can tell at a glance that a row holds the conversation you expect.

**Restore map age.** If you use [claude-tmux-continuity](https://github.com/dohgren78/claude-tmux-continuity), the header shows how old its session map is (`restore map saved 3m ago`). Past 30 minutes it turns red (`restore map 9h old`): a restore after a crash would then bring sessions back in the state they had at that save. `CLAUDE_DASH_SNAPSHOT` overrides the file, `CLAUDE_DASH_SNAPSHOT_STALE` the limit in seconds.

## Daemon-aware merge

Claude Code 2.1.x runs each session as **two processes**: a daemon-hosted **bg job** (`kind: "bg"` — does the actual work, owns the model/status/context, but has no tty) and an **interactive client** (`kind: "interactive"` — owns the tmux pane that renders it). There are also `--bg-spare` pre-warm processes.

claude-dash presents these as **one logical row**: identity, model, status, and context come from the bg job; the **jump target comes from the interactive client's pane**. Spares are filtered out. Correlation is keyed on the bg job's `jobId` (which names its daemon socket and transcript) — not its `sessionId`, because those can diverge between Claude Code builds.

When correlation can't be completed the TARGET column says so instead of failing silently:

- `detached` — a bg job that resolved fine but has no interactive client attached (nothing to jump to).
- `unlinked?` — the bg job's daemon identity couldn't be resolved (socket/transcript/jobId missing). Usually means a Claude Code update changed the daemon layout — run `--doctor`.
- `ambiguous?` — two or more bg jobs share the same daemon instance + cwd and can't be uniquely paired.

## `--doctor` — self-check

Because the dashboard reads **undocumented Claude Code internals** that can change between releases, `claude-dash --doctor` runs a read-only checklist of every layout assumption against your live sessions and reports `PASS`/`WARN`/`FAIL`:

```sh
~/.claude/bin/claude-dash.sh --doctor
```

It reports the detected Claude Code version (and the version the assumptions were validated against), the daemon instance count, per-bg-job socket/transcript resolution, per-interactive-client pane resolution, the merge tally (merged / detached / unlinked / ambiguous), and a session-json schema probe. If a future update breaks the dashboard, `--doctor` names the exact missing piece so it's a two-minute fix rather than an investigation.

## How it works

- **Live sessions** come from `~/.claude/sessions/<pid>.json` (`pid`, `status`, `waitingFor`, `cwd`, `sessionId`, `kind`, `jobId`, `updatedAt`). Dead PIDs are filtered out; `--bg-spare` processes are excluded.
- **tty → pane** mapping is resolved at query time by joining `ps -o tty= -p <pid>` against `tmux list-panes -a` — no stale cache.
- **Model & context** are parsed from the session transcript (`~/.claude/projects/<slug>/<jobId-or-sessionId>*.jsonl`), from the last main-chain token-usage record.
- **Blocked rows** are tmux panes whose foreground program is `claude` (or a bare version number, the native build's process name) on a tty that no live session file claims.
- **`older chat`** compares the last message time before the session's `startedAt` across the transcripts of the project folder. A "newest" verdict is cached per session under `~/.cache/claude-dash/fresh/` and dropped when the session ends.
- **Dormant (`z`) sessions** are the ones you slept with `x`, recorded in `~/.claude/.claude-dash-slept` (`sessionId` → tmux name → `cwd`). Resume targets the exact `sessionId`, reopening that precise conversation under its original name — not "the most recent one in the directory."

## Read-only

The script never writes Claude session state and never touches tmux session-persistence tooling (resurrect / continuum / restore). The only mutations are the explicit `Enter` actions — **jump** (`select-window` / `select-pane` / `switch-client`) for a live row, or **resume** for a dormant row — `n` (opens a registry project after `Enter`, same spawn path as resume), `R` and `i` (open the chosen conversation in a tmux session, or jump to it if it is already running), `x`, which sleeps a live session by killing its tmux session (the conversation persists), `L`, which replaces the `claude` process of an idle pane with one that resumes the newer conversation, and `X`, which rewrites only the dashboard's own slept list and never touches transcripts. `--doctor`, `--list`, `--preview`, and `--id-preview` are pure reads.

## Compatibility & assumptions

- **macOS** as written — it uses BSD `tail -r`, `stat -f`, `ps -o tty=`, and `stty size </dev/tty` for width. On Linux, swap `tail -r`→`tac` and `stat -f %m`→`stat -c %Y`.
- Reads **Claude Code's internal file layout** and **daemon architecture** (`~/.claude/sessions/<pid>.json`, `/tmp/cc-daemon-<uid>/<instance>/`, transcripts under `~/.claude/projects/`). These are undocumented internals and change between versions — run `--doctor` after a Claude Code update; if it reports a `FAIL`, that's the first place to look.
- The bg-job ↔ interactive-client correlation is a `(daemon instance + cwd)` heuristic; two bg jobs in the same directory can't be uniquely paired (shown as `ambiguous?`).

## State & recovery

The dashboard is stateless except for one file: **`~/.claude/.claude-dash-slept`** — appended each time you sleep a session with `x`, one line per sleep (`<sessionId>\t<tmux-name>\t<cwd>`). The dormant `z` list is built entirely from it (entries that aren't currently live and still have a transcript; newest name per `sessionId` wins).

- **Forget one row:** press `X` on a dormant row. It rewrites the slept list without that session (temp file + rename, serialised against `x` by a `.claude-dash-slept.lock` directory); `X` is the per-row alternative to `rm`. The conversation itself stays: reopen it later with `R` on that project or `i` with its session ID.
- **Clear the slept list:** `rm ~/.claude/.claude-dash-slept`. (Conversations are untouched — this tool never deletes transcripts.)
- **Rebuild it after data loss:** the conversations live on as transcripts, so you can reconstruct one resumable entry per project (most-recent non-live transcript):

  ```sh
  live=$(for f in ~/.claude/sessions/*.json; do ps -p "$(jq -r .pid "$f")" -o pid= >/dev/null 2>&1 && jq -r .sessionId "$f"; done)
  for d in ~/.claude/projects/*/; do
    for tf in $(ls -t "$d"*.jsonl 2>/dev/null); do
      sid=${tf##*/}; sid=${sid%.jsonl}
      case $sid in agent-*) continue;; esac
      printf '%s\n' "$live" | grep -qxF "$sid" && continue
      cwd=$(grep -m1 -o '"cwd":"[^"]*"' "$tf" | sed 's/.*"cwd":"//;s/"$//')
      printf '%s\t%s\t%s\n' "$sid" "${cwd##*/}" "$cwd" >> ~/.claude/.claude-dash-slept
      break
    done
  done
  ```

- **After moving/renaming a project directory:** the transcript slug is derived from the launch cwd (`slug = cwd` with `/`→`-`), so relocating a project orphans its transcripts under the *old* slug — dormant `z` rows lose their transcript (they drop off or can't resume) and the `cwd`/model/ctx parsing breaks. A compat **symlink** makes it sharper: a session launched *via* the symlink is filed under the symlink's path-slug while its recorded `cwd` is the realpath, so resuming from the real directory looks in a slug that may not exist. Recover by realigning all three (transcript dir, slept `cwd`, name) to the new path:

  ```sh
  OLD=/old/abs/path; NEW=/new/abs/path
  os=${OLD//\//-}; ns=${NEW//\//-}
  # 1. move (merge) the transcript dir into the new slug — non-destructive
  mkdir -p ~/.claude/projects/"$ns"
  mv -n ~/.claude/projects/"$os"/*.jsonl ~/.claude/projects/"$ns"/ 2>/dev/null
  # 2. repoint cwd + relabel a default name (== old basename) in the slept file, drop dupes
  ob=${OLD##*/}; nb=${NEW##*/}
  awk -F'\t' -v O="$OLD" -v N="$NEW" -v ob="$ob" -v nb="$nb" 'BEGIN{OFS=FS}
    {if($3==O)$3=N; if($2==ob)$2=nb} !seen[$0]++' ~/.claude/.claude-dash-slept > /tmp/s \
    && mv /tmp/s ~/.claude/.claude-dash-slept
  # 3. drop any compat symlink so new sessions stop landing under the old slug
  [ -L "$OLD" ] && rm "$OLD"
  ```

  Custom names that differ from the directory basename (step 2 only renames a name that equals the *old* basename) are left alone. If your shell aliases `rm`/`mv` to `-i`, note they can silently no-op under a non-tty — use `/bin/rm`/`/bin/mv` in scripts.

## License

[MIT](./LICENSE) — no warranty, use at your own risk.

## Remote runners

Sessions running on another machine can appear in the same list. Nothing is hard-coded: runners come from `~/.config/claude-dash/remotes.tsv` (override with `CLAUDE_DASH_REMOTES`), one per line, tab-separated:

```
# name   ssh_host   list_command   attach_program
myrunner	myrunner	/path/to/session-list	/path/to/attach-tool
```

- `name` matches `[a-z0-9-]{1,20}`. `attach_program` may hold several words; the session name is appended as the last argument.
- `list_command` runs on the host and prints one line per session: `label<TAB>name<TAB>created_epoch<TAB>activity_epoch<TAB>attached`.
- `claude-dash-poll.sh` (run it from cron or a launchd/systemd timer every ~15 s) runs each list command over ssh with ControlMaster reuse, a 4 s connect timeout and a 20 s kill timer, then writes `~/.cache/claude-dash/remote-<name>.tsv` (override `CLAUDE_DASH_CACHE`). On failure the old file stays.
- `claude-dash.sh` only reads that cache and never opens a network connection. A snapshot older than `CLAUDE_DASH_REMOTE_STALE` seconds (default 45) is shown dim with `stale <age>`.
- Remote rows are a group of their own in every sort: below your local sessions, and above the dormant ones in the default status sort.
- A session named `<runner>_<project>_<job>` shows the project under PROJECT and `<runner> <job>` under TARGET. Any other name is shown as it is.
- Enter on a remote row runs the attach program with the session name. Remote rows cannot be slept or forgotten.
- Cache lines are treated as data: names are validated, epochs must be numeric, anything non-printable is dropped.
