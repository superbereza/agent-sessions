---
name: agent-sessions
description: "Spawn, message, list and close coding-agent sessions — Claude Code, Codex, or any CLI agent — in herdr workspaces, tmux, or bb (getbb.app threads — pass --backend bb; agent and backend otherwise picked from a settings file). PRIMARY use — start a NEW session in any folder without leaving the current one: \"create another chat with Claude\", \"spin up a Codex session in <folder>\", \"подними сессию / подними кодекс\", \"open a new chat in <folder>\", \"заведи чат/сессию в бб\", \"new thread in bb\", \"spawn in bb\" (use --backend bb), hand a task off to a fresh session, run a parallel agent in another repo, get a second opinion from another agent (--agent codex; --prompt / --prompt-file seeds the first task; Claude sessions appear as a Remote Control chat on the user's phone). ALSO use to DRIVE or CLOSE running sessions — send a message into a live one (\"tell the <X> session\", \"ask codex in <X>\", \"reply to that session\"), list them, end one. BRANCH a conversation — \"сделай ветку этого диалога\", \"branch this chat\", \"форкни разговор\", \"ответвись отсюда\" — `agent-sessions branch [title]` forks the current (or `--from`) session into a NEW registered chat that carries its history, leaving the original running (`--worktree` for a fresh git worktree; works on bb and on claude herdr/tmux sessions). When a session is asked to close ITSELF — \"close this session\", \"end this chat\", \"self-close\", \"закрой / заверши эту сессию\" — run `agent-sessions self-close` from inside it (do NOT use the app-level \"end chat\": it leaves the process running). After a herdr restart, `agent-sessions heal` restores sessions' launch flags. Settings: `agent-sessions config show`. Moving a machine from tmux to herdr: the tmux-to-herdr skill; moving plain Claude Code or Codex into bb: the sessions-to-bb skill."
---

# agent-sessions

Start a fresh agent session in any folder, talk to running ones, close them. Two independent choices:

| | options | default |
|---|---|---|
| **agent** — what runs | `claude`, `codex`, any CLI from `[agents.<name>]` in the settings | `default_agent` (claude) |
| **backend** — where it lives | `herdr` (workspace + named agent), `tmux` (detached session), `bb` (a getbb.app thread — opt-in) | `auto`: herdr if its server runs, else tmux |

Claude sessions become a **Remote Control chat** on the user's device by themselves, so `spawn`
prints a status, not a link (`--url` only when asked). Codex and other agents have no such chat —
the user reaches them through herdr (`herdr agent attach <name>`, herdr's web UI) or `tmux attach`.

> **Invoking:** call `agent-sessions` directly (bash + python3, no setup step).

## Commands

| Command | Action |
|---------|--------|
| `agent-sessions spawn <path> [name] [flags]` | New session in `<path>` (created if missing). The `spawn` verb is required. |
| `agent-sessions ls` | Running sessions, every backend, every agent |
| `agent-sessions send [--raw] [--force] [--file F\|-] <session> [<text…>\|-]` | Message a **live** session, with a from/reply header (`--raw` omits it); long or multi-line text: `--file F`, or `-` / `--file -` for stdin |
| `agent-sessions kill <session>` / `kill --all` | Close; processes are made sure to be gone. `--all` on herdr touches only sessions agent-sessions spawned |
| `agent-sessions move <session> --to bb\|herdr\|tmux` | Re-adopt the session on another backend (stops it on the source, resumes it on the target; never destructive) |
| `agent-sessions branch [title] [--from <s>] [--worktree [--base B]] [--seed T\|--seed-file F] [--prompt T\|--prompt-file F] [--at SEQ]` | **Fork** a conversation into a NEW registered session that carries its history; the original keeps running, untouched. Default source: the **current** session. bb + claude on herdr/tmux (see below) |
| `agent-sessions rename <session> <new-name> [--no-relaunch]` | Rename a session's title. **bb**: instant (`bb thread update` + registry). **herdr claude**: the live RC chat name is baked into the launch flag, so by default it **relaunches** (reconnect) to apply the new name — skipped if the session is busy; `--no-relaunch` = metadata only. **herdr codex/other** & **tmux**: instant. Only sessions we track (not bracketed in `ls`) |
| `agent-sessions self-close` | From **inside** a session: deregister from claude-keep, close itself |
| `agent-sessions refresh <session>` | Claude: re-issue `/remote-control` for a fresh URL (**same** chat) |
| `agent-sessions reconnect <session>` / `reconnect --all` | Claude: release the stale RC chat + relaunch → a **fresh, correctly-named** chat under the **current** claude.ai account. Use after an account/org switch, or when a session's RC chat kept a wrong/auto name |
| `agent-sessions heal [--dry-run]` | herdr: relaunch sessions herdr auto-resumed without their flags (and auto-runs `reconnect --all` when it detects the claude.ai account changed) |
| `agent-sessions agents` | Known agents and their executables |
| `agent-sessions config [show\|path\|init\|edit]` | Settings |

### Spawn flags

| Flag | Effect |
|------|--------|
| `--agent, -a <name>` | `claude`, `codex`, or a configured agent (default: `default_agent`) |
| `--prompt, -p <text>` | First message — the session starts working on it at once |
| `--prompt-file <file>` | Same, from a file: use it for long / multi-line seeds (any quotes, `$`, parens are safe) |
| `--resume, -r <id>` | Resume a conversation (Claude: session uuid; Codex: session id from `codex resume`) |
| `--model, -m` / `--effort, -e` / `--permission-mode` | Override the agent's settings for this session |
| `--url, -u` | Claude: also print the claude.ai/code link |
| `--backend tmux\|herdr\|bb` | (any command) override the backend |
| `--agent <name>` on `send` / `kill` / `refresh` | only consider sessions of that agent |

`[name]` = session title (and Claude's chat title): `rc_prefix` + folder name by default; a name
with `/` is used verbatim. An exact duplicate is numbered `name-2`.

## Examples

```bash
agent-sessions spawn ~/dev/myproject                                   # Claude, title dev-serv-in/myproject
agent-sessions spawn ~/dev/myproject review --agent codex --prompt-file /tmp/task.md
agent-sessions spawn ~/dev/repo --model opus --effort high --prompt "fix the failing tests"
agent-sessions ls
agent-sessions send review "anything else in the diff?"
agent-sessions kill review
```
Output:
```
SESSION: dev-serv-in/myproject
AGENT:   claude
BACKEND: herdr (agent myproject, pane w4:p1, workspace w4)
STATUS:  remote-control active          (other agents: "ready")
ATTACH:  herdr agent attach myproject
```
Exit `1` if the agent never got ready, a startup dialog would have swallowed the seed prompt
(the screen is printed — answer it, then `send`), or Claude's Remote Control didn't come up in 45s.

## Settings

`~/.config/agent-sessions/config.toml` (`agent-sessions config init` writes the commented example).
Precedence: built-in default < file < `AGENT_SESSIONS_<KEY>` env < flag. `config show` prints all.

```toml
backend = "auto"            # auto | tmux | herdr
default_agent = "claude"
rc_prefix = "dev-serv-in/"  # prepended to titles without "/"
message_header = "[from {from} — to reply: agent-sessions send '{from}' \"<your answer>\"]"

[agents.claude]
permission_mode = "auto"    # bypass | auto | acceptEdits | default | plan
model = ""                  # "" = the agent's own default
effort = ""
[agents.codex]
permission_mode = "bypass"  # bypass | auto (workspace-write + on-request) | read-only | default
[agents.goose]              # any CLI: command (+ optional herdr_kind, ready_regex, exit_cmd)
command = "goose session"
```
Per-agent keys: `permission_mode`, `model`, `effort`, `bin`, `extra_args`; for custom agents also
`command`, `herdr_kind` (if herdr knows it: gemini, opencode, pi, amp, …), `ready_regex`, `exit_cmd`.

**Before spawning, confirm the agent and model** the user wants (don't silently inherit a default
that may be unavailable on an unwatched remote session); if they don't care, say you're using the
defaults.

## Referring to sessions

`send` / `kill` / `refresh` accept what you'd say out loud: the **chat title as on the phone**
(`dev-serv-in/fleetos-park-tz`), its tail after `device/` (`fleetos-park-tz`), the herdr workspace
label (`park-tz`), an agent name or pane id (`w4:p1`), or the tmux name (`cc—…` claude, `cx—…` codex,
`<agent>—…` others). For Claude sessions the title is found even when herdr resumed them bare or
another tool started them — it is read from the session's transcript (`custom-title`).
Ambiguous → error listing matches (never a guess). A workspace often holds **two agents** (e.g. a
claude and a codex pane): add `--agent claude|codex` to pick one, or use the pane id.

## Messaging — `send`

Delivers the text as one paste + Enter (multi-line safe) into the live session, prefixed with the
`message_header`: `[from <your session> — to reply: agent-sessions send '<your session>' "…"]`.
The receiver knows who asks and how to answer — a two-way session-to-session channel (herdr has no
built-in agent messaging). A herdr agent **blocked on a dialog** is refused — look first:
`herdr agent read <name>`.

**tmux** is typed into only when it is safe: the agent is running and its own **empty input line** is on
the screen. A dialog or menu, a half-typed draft, Claude's `!` shell mode, scroll mode, or a bare shell left
by an agent that exited → exit `1`, "NOT sent" and why. Look with `tmux attach`, then send again. The screen
is checked once more before Enter; if a dialog opened in between, Enter is not pressed (the text may stay in
the input line). A busy target is fine: the message queues. `--force` skips the checks — only after you have
looked, e.g. when an agent update changed its screen. The check knows Claude and Codex; for other CLIs it only
makes sure a bare shell isn't in front, and prints a note.

Long or multi-line text — never squeeze it into one quoted argument: put it in a file and use
`--file F`, or pipe it with `-` (`printf '%s' "$msg" | agent-sessions send <session> -`). Before 1.4.3 `-` was
sent literally as the message «-».

## Ending a session — `self-close` / `kill`

`self-close` is how a session ends itself on request. It (1) deregisters from `claude-keep` if
installed — before dying, so a self-heal timer doesn't relaunch it; (2) closes its own herdr
workspace / tmux session; (3) makes sure the processes are gone (claude ignores SIGHUP and would
orphan in tmux, pinning RAM). Never the app's "end chat" — that leaves the process running.

## herdr specifics

- herdr-known agents (`claude`, `codex`, …) start via `herdr agent start <name> --kind <k>` — the
  canonical executable on a pane's PATH; others run as a plain command (`pane run`).
- **After a herdr restart** herdr resumes panes itself, but bare (`claude --resume <id>`,
  `codex resume <id>`): Claude's chat gets a derived name, permission mode / model reset.
  `agent-sessions heal` quits such sessions (only when idle) and relaunches them with the saved
  parameters + resume — the conversation continues. Needs herdr's integration for that agent
  (`herdr integration install claude|codex`) so herdr knows the session id.
- Sessions agent-sessions didn't spawn show in `ls` as `[workspace-label]` and are left alone.
- **Escape hatches:**
  ```bash
  herdr agent list                                    # every agent + status idle/working/blocked/done
  herdr agent read <name|pane> --source recent-unwrapped --lines 80
  herdr agent send-keys <name|pane> down enter        # answer a startup dialog
  herdr pane send-keys <pane> ctrl+c                  # clear a stuck shell `quote>`
  herdr workspace close <ws>                          # last-resort close
  ```
  Known first-run dialogs: Claude "Resume session?" → pick the full resume; Codex "1 hook needs
  review" (herdr's hook, once after `herdr integration install codex`) → `t` to trust, then `esc`.

## Renaming a session — `rename`

`agent-sessions rename <session> <new-name> [--no-relaunch]` changes a session's title on
whatever backend it lives on. `<new-name>` follows the same rule as a spawn name: `rc_prefix`
is prepended unless the name contains `/`.

- **bb** — `bb thread update --title` + a registry rekey. Instant and complete: the new title
  shows in the bb UI right away.
- **herdr codex / other agents, and tmux** — instant: the title comes from the registry (codex)
  or the tmux session name, so the rename lands immediately; the herdr attach-name is updated too.
- **herdr claude** — the live Remote Control chat's name is **fixed in the `--remote-control`
  launch flag**, so it can only change by relaunching. By **default `rename` relaunches**
  (same machinery as `reconnect`) to give the phone chat its new name — but only if the session
  is **idle** (a busy one is left running and skipped with a note). Pass **`--no-relaunch`** to
  just stage the new title in the registry and leave the live chat alone (apply it later with
  `reconnect`).
- Only sessions **we track** (in the registry, not bracketed in `ls`) can be renamed — an
  externally-spawned pane is refused, like `move` refuses it.

```bash
agent-sessions rename dev-serv-in/old-name new-name            # herdr claude: relaunches if idle
agent-sessions rename old-name new-name --no-relaunch          # herdr claude: stage only, keep live chat
```

## Remote Control: account switches & renaming (`reconnect`)

The RC chat name is fixed **server-side when the chat is first created** — a relaunch (incl.
`heal`) only **re-attaches the conversation's existing chat** (`tengu_bridge_unarchive_on_resume`)
and **keeps its old name and old-account binding**; the `--remote-control '<name>'` flag is honored
**only for a brand-new chat**. Two fallouts:

- **The signed-in claude.ai account / org changes on the machine** (e.g. a different login): *every*
  session's RC goes dead at once — the pane shows `Remote Control disconnected — signed-in claude.ai
  account or organization changed on this machine`. The sessions still run with their flags, so
  `heal` on its own would say "nothing to do".
- **A chat kept a wrong/auto name** (`<hostname>-<rand>` like `vm15925263-example-com-zippy-cookie`,
  or a derived `ai-sdlc-3b`) — typically because RC was enabled *after* launch via a `/remote-control`
  slash instead of the launch flag.

**Fix — `agent-sessions reconnect`:** it releases the stale chat (drives `/remote-control` →
"Disconnect this session") and relaunches with the saved `--remote-control '<title>'` → a **fresh,
correctly-named** chat under the current account. `reconnect --all` does every registry claude
session; `reconnect <session>` does one. It only touches **idle** sessions and verifies a **new**
chat URL. `heal` detects an account change (it compares `~/.claude.json` `oauthAccount.accountUuid`
against the last seen, stored at `config dir/account`) and runs `reconnect --all` for you.

- The old auto-named chats **don't pile up**: disconnecting releases them, so no stale duplicates
  linger on the device.
- Never enable RC with a post-launch `/remote-control` slash to *name* a chat — it creates an
  auto-named chat you then have to `reconnect`. Name at launch (spawn does this).
- Big/old conversations pop a "Resume this conversation? 1. Resume / 2. Start new" dialog on
  relaunch — `reconnect` answers **1** (never 2 — it discards). RC can take 30–60 s to re-attach on
  huge sessions and the "…is active" line gets flooded off-screen by artifact-monitor lines;
  attach is confirmed via the state-file bridge, not the pane text.

## bb backend (getbb.app)

Opt-in (`--backend bb`, or `backend = "bb"` in settings): a session is a **bb thread** in bb's
own server + web UI, **not** a Remote Control phone-chat. bb must be running (tailnet UI on
`:3443`). `spawn` puts the thread in the project **matching the cwd's git remote** — so all
worktrees of one repo share a single project (not a project-per-cwd). For a repo with **no git
remote**, or to override, pass `--project <id|name>` (created if the name is new). `send` / `ls`
/ `kill` drive it through the `bb` CLI. `refresh` prints the bb UI URL (no RC);
`self-close` / `whoami` are unsupported (a bb thread is not a PTY this process runs in); `heal`
and `reconnect` skip bb entries — bb persists and resumes its own threads.

`--model` and `--effort` (or the settings' `model` / `effort`) go to bb as the thread's model and
reasoning level. `--permission-mode`: `bypass` → bb `full`, `auto` → `auto`, `acceptEdits` →
`accept-edits`; other modes (`default`, `plan`, `read-only`) are refused — bb has no equivalent.
Without the flag a bb thread is always `auto`: the settings' `permission_mode` is **not** applied to
bb. When `--resume` finds a thread that already owns the conversation, that thread is reused and only
the flags you pass change it (the mode only together with `--prompt`).

**Adopt** an existing session into bb:
`agent-sessions spawn <cwd> <title> --backend bb --agent claude|codex --resume <id>` — bb drives the
real session in place. `<id>` is the claude session uuid or the codex session id; bb keys both off
`provider_thread_id`, so the repoint resumes the real conversation (codex verified 2026-12-02 — the
adopted thread recalled full prior context). The cwd must match the session's. Prior scrollback isn't
mirrored into bb's UI, but the agent keeps full context. `move` discovers a codex id automatically
(from `~/.codex` rollouts); for a bare `spawn --resume` you pass it.

## Moving a session — `move`

`agent-sessions move <session> --to bb|herdr|tmux` re-adopts a session on another backend. A
session's identity is its Claude `.jsonl` (uuid + cwd), so all three backends are just drivers
(`claude --resume <uuid>`); move **stops it on the source, then resumes it on the target**.
**Never destructive** — if the target fails to start, the printed `recover:` line re-adopts it.
Invariant: one uuid is driven by one backend at a time (move stops the source first). The
source's **model params** (model / effort / permission-mode) are carried to the target;
a move to bb is refused, with the source left running, if bb has no such permission mode.

**RC chat on move-out of herdr:** by default move **cleanly disconnects** the old Remote
Control chat (`/remote-control` → Disconnect) so it **disappears** from claude.ai. Pass
**`--keep-rc`** to instead leave it as a **ghost** ("Can't reach your computer — will reconnect")
— useful when you want the old RC chat to stay around. **Ask the owner which they want** when it
isn't obvious. (Same flag on `move --self`.)

**Self-move** — moving the session you are *inside*: closing your own herdr pane kills the mover
mid-move, so use `agent-sessions move --self --to <backend> [name]`. It writes a **detached**
mover (`setsid`, outlives this process), closes the pane, waits for the `--resume` lock, then
adopts on the target — i.e. it runs **not from the pane**. This session ends and resumes on the
target; the mover's log path and a `recover:` command are printed. (The caller triggers it;
agent-sessions never self-kills the current session on its own.)

## Branching a conversation — `branch`

`agent-sessions branch [title]` **forks** a session into a NEW chat that carries the parent's
full history up to now, then **registers** it (so it shows in `ls` and is driven like any other
session). The original is **never touched** and keeps running — "going back" is just staying in
it, no resume needed. This is for *"make a branch from you / сделай ветку этого диалога"*.

Works on **bb** sessions (via `bb thread fork`) and **claude** sessions on **herdr/tmux**
(via `claude --resume <uuid> --fork-session --session-id <new>`) — both carry the full history
natively; a plain `spawn` + a seed does **not**. codex has no fork primitive, so a codex source
errors. The fork lands on the **source's backend** (a bb source → a bb thread; a herdr/tmux claude
source → a herdr/tmux pane).

- **Source:** the **current** session by default — the bb thread this process runs in
  (`$BB_THREAD_ID`), else the current herdr pane (`$HERDR_PANE_ID`). A current *tmux* session isn't
  auto-detected — branch it by name with `--from`. `--from <session>` is resolved like `send`/`kill`
  (or a raw `thr_…` for bb).
- **Title:** `[title]` gets the `rc_prefix` (e.g. `dev-serv-in/<title>`); omitted → `<source>-branch`
  (uniquified `-branch-2`, … so a repeat branch never clobbers a tracked entry). Pass a clean one —
  the point is to avoid the ugly auto names a bare `bb thread fork` leaves.
- **`--worktree`** forks into a **fresh git worktree** environment (off `--base <branch>` if given);
  **without it** the fork reuses the source's cwd — the *discussion-branch* case (no worktree).
- **`--prompt`/`--prompt-file`** gives the fork its first task (omit → an **idle** fork that waits
  for the owner).
- **bb-only extras:** **`--seed`/`--seed-file`** persists an agent-only *branch rule* (bb's
  `--agent-context-seed`), and **`--at SEQ`** forks at a past turn instead of the tip. The claude
  herdr/tmux path has no equivalent (the fork always carries the whole transcript to the tip), so
  these are ignored there.

```bash
agent-sessions branch zavod-harness-v2 --seed "Only design + knowledge tree; no merges here."   # bb source
agent-sessions branch fix-retry --from dev-serv-in/park-tz --worktree --base main --prompt "Try the retry-queue approach."
```

## Reporting back

Give the **title** and agent: "Codex session `dev-serv-in/review` is up (herdr agent `review`)".
For Claude add that the chat is on their phone; only if asked, re-run with `--url` and show a
Markdown link.

## Notes

- Requires `python3` and tmux and/or herdr (≥ 0.9); `claude` ≥ 2.1.51 for Remote Control.
- Spawn pre-trusts the folder for the agent (`~/.claude.json` / `~/.codex/config.toml`) so no
  trust dialog blocks startup; it is left in place afterwards.
- On another machine: `ssh <host> "bash -lc 'agent-sessions spawn <path> [name]'"`.
