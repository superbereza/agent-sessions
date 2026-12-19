---
name: session-teleport
description: "Continue a Claude Code chat on a different machine (or move it to another directory) with `agent-sessions teleport` — \"continue this chat on the server\", \"перенеси сессию на сервер / на мак\", \"продолжим на другой машине\", \"teleport this session\", \"session handoff\", \"move this chat to another cwd\". Optionally also moves the project the chat is about. Run `teleport preflight` on the SOURCE first so uncommitted/gitignored files are not silently left behind, then `teleport <uuid> <target-host>` ships the transcript (+ memory) and lands it on the target as a resumed, registered session. Accepts a Claude uuid or a Codex session id. Supersedes the standalone claude-session-teleport plugin."
---

# session-teleport

Move a live Claude Code chat — plus, optionally, the files it is about — from one machine to
another: Mac → server, server → Mac, server → server. Everything is one command family,
**`agent-sessions teleport`**. The old standalone `claude-teleport` CLI is superseded.

| Command | Purpose |
|---|---|
| `agent-sessions teleport preflight <dir>…` | **Run first, on the source.** Per project: git state + important gitignored files, then recommends `clone` (git) vs `rsync`. Informational, always exit 0. |
| `agent-sessions teleport config-delta <target-host>` | Read-only diff of this machine's `~/.claude/settings.json` vs the target's (over ssh): marketplaces, plugins, hooks, MCP; flags Mac-only plugins. |
| `agent-sessions teleport rsync <src> <dst> [--dry-run] [--delete] [--exclude-from F] [--yes]` | Project copy with sane excludes but **including `.git/` and `.env*`**; size gate blocks silent multi-GB transfers. |
| `agent-sessions teleport exit-worktree <session\|uuid> [--dry-run]` | Drive a **live** session out of its git worktree via `ExitWorktree` (verified through `/proc/<pid>/cwd`). |
| `agent-sessions teleport <uuid> <target-host\|localhost> [flags]` | The transfer itself: transcript + project memory, then land on the target. |

Transfer flags: `--to auto|bb|herdr|tmux` (backend on the target, default `auto`), `--clone`
(default) / `--migrate`, `--target-cwd <abs path>`, `--note <text>`, `--name <title>`,
`--model M`, `--effort E`, `--allow-worktree`, `--force` (overwrite an existing target
transcript), `--dry-run` (print the plan, ship nothing), `--no-remote-control`.

Note: the session argument must currently be the **session uuid** (a bare 36-char uuid);
named-session lookup is not wired for the transfer itself. Current session uuid: newest
`~/.claude/projects/<cwd-encoded>/*.jsonl`, or `$CLAUDE_SESSION_ID` / `$CLAUDE_CODE_SESSION_ID`
when set. Ask the user if unclear.

**Codex:** `teleport` also accepts a **Codex session id**, auto-detected by which store holds it
(`~/.codex/sessions/**/rollout-*-<id>.jsonl` = codex, `~/.claude/projects/*/<id>.jsonl` = claude).
Clone and `--migrate` both work (codex `--migrate` to localhost is a no-op; a codex session whose cwd is a git worktree is refused, as for Claude, unless you pass --allow-worktree); `--to auto|bb|herdr|tmux` lands it. Codex has no Remote Control
chat, so there is no RC — it is reachable via herdr/tmux/bb. Codex has no project memory to copy.

## Which machine am I on? (read this first)

A handoff has a **direction**, and which side you are on is load-bearing. After a clone there
is no felt "I moved" — the conversation just continues.

- **Source-side inspections happen on the source, BEFORE transfer**: uncommitted work,
  important gitignored files (`.env`, local DBs), secrets, `git status`. `teleport preflight`
  automates this. Do it first.
- After landing, the resumed agent is **on the target** with the copied history. It **cannot
  see the source's working tree**. Skip the pre-transfer check and any unpushed/gitignored
  data is silently gone.
- If both machines share a network (Tailscale), the target *can* `ssh <source-alias>` back —
  handy for a forgotten file, but not a substitute for the pre-transfer check.
- To know where you are right now: `uname -s` + `hostname`. Don't assume.

## Target prerequisites

The target must have **`agent-sessions`**, **`claude` (logged in)** and **`python3`**. The
transfer probes for them over ssh (checking known install paths, not the lying non-login PATH)
and aborts with `target … is missing: …` before shipping anything. Install them there first.

## Pre-flight: config of the chat

Before the transfer, see what the source has that the target may lack:

```bash
agent-sessions teleport config-delta <target-host>
```

It prints marketplaces to add, plugins to install (Mac-only ones flagged `Mac-only - likely
SKIP`), and hooks/MCP to review; or `target already mirrors source`. Show the user and ask
which deltas to apply (default: marketplaces + portable plugins; skip Mac-only, hooks, MCP
unless asked).

Applying on the target:

- **Marketplaces**: copy the source `extraKnownMarketplaces` entry verbatim (keep its
  `autoUpdate`); private repos need `gh auth login` on the target.
- **Plugins**: `ssh <host> 'claude plugin install <name>@<marketplace>'` (writing
  `enabledPlugins` alone does not install).
- **Hooks**: copy the snippet, warn about platform-specific binaries.
- **MCPs**: usually skipped — OAuth/local-process credentials don't transfer.

## Pre-flight: project needs

If the chat is about a dev project that also moves, files are not the whole story. Scan the
source for markers, then ask the user 3-4 targeted questions instead of discovering gaps
after landing:

| Marker | Implies on the target |
|---|---|
| private git remotes / submodules | `gh auth login` / SSH deploy key |
| `~/.ssh/config` hosts the project uses | keys + config must be provisioned (keys never auto-transfer) |
| env vars used in code but absent from `.env*` | live in shell profile / CI; ask how to provide |
| `docker-compose.yml`, `Procfile`, `localhost:5432/6379` refs | running services must exist |
| `.nvmrc` / `.python-version` / `engines` / README prerequisites | runtimes and system tools |

Default stance: **never auto-copy out-of-tree secrets** (Keychain, `~/.secrets/`, shell
profile values, SSH keys). List them by name; the user hands each over explicitly.

## Clone vs migrate

Claude's session registry is **account-wide**: the uuid is global, not per machine. Two
machines holding the same uuid and both activating Remote Control fight each other. Bridge
state (`bridge-session` lines, `bridgeSessionId` fields) is baked into the jsonl too.

- **`--clone` (default, safe)** — new uuid, rewritten everywhere in the jsonl, bridge entries
  stripped so the target gets a fresh Remote Control bridge. Source keeps working untouched;
  two independent branches diverge from the moment of the copy.
- **`--migrate`** — same uuid, no rewrite, no strip. Both machines see one session; the most
  recent activation wins and the source typically gets archived in the UI. For a deliberate
  one-way move — **plan to stop using the source.**

## Decision tree

1. **Scope.** Chat cwd is one repo: handle it. Broad cwd like `~/dev`: ask which projects to
   bring; never blindly rsync the whole thing.
2. **`teleport preflight <dir>…` — REQUIRED, on the source.** It reports uncommitted work,
   unpushed commits, important gitignored files, and recommends:
   - **clone** (clean and pushed) — `ssh <host> "cd <path> && git pull"` or `gh repo clone`.
   - **rsync** (dirty / unpushed / important ignored files) — `teleport rsync`.
   Show the recommendation; the user confirms per project.
3. **Size gate (mandatory before any rsync).** `teleport rsync` aborts when the source is over
   `RSYNC_CONFIRM_THRESHOLD_MB` (default 200) and prints a per-dir breakdown. Show it to the
   user and ask what to bring (typically: git for tracked files + rsync only the gitignored
   dirs the task needs; heavy media/datasets stay behind). Re-run with `--yes` only after the
   user confirmed scope. A `.handoff-ignore` in the source dir is honoured as extra excludes.
   Use `--dry-run` first when unsure; `--delete` removes extra files on the target.
4. **Worktree guard.** If the session's cwd is a git worktree (`.claude/worktrees/...`),
   copying the jsonl cannot move it: `--resume` replays the `EnterWorktree` state and
   re-enters a path that won't exist on the target. The transfer **refuses** and points at:
   ```bash
   agent-sessions teleport exit-worktree <session|uuid>   # --dry-run to preview
   ```
   which asks the live session (via `agent-sessions send`, any backend) to call
   `ExitWorktree` and waits up to ~30 s for `/proc/<pid>/cwd` to leave the worktree. Then
   transfer. `--allow-worktree` overrides only if the identical worktree path exists at the
   destination.
5. **Transfer the chat:**
   ```bash
   agent-sessions teleport <uuid> <target-host> --note "course/materials stayed on the Mac"
   ```
   - Target cwd: `--target-cwd <abs path>`; default rebases `/Users/<u>/...` to
     `/home/<u>/...`, else same path. Symlinks are resolved **on the target** before the
     project dir is encoded.
   - `--target-cwd` also *relocates* a session between directories, including with
     `localhost` (pure local file ops, no spawn; resume with `claude --resume <uuid>` in that
     cwd). A session is its `<uuid>.jsonl` plus a cwd, and `claude --resume` looks in the
     **current cwd's** project dir.
   - Project memory (`memory/`) ships only if the target has none (never overwritten).
   - An existing target transcript blocks the run unless `--force`.
   - `--dry-run` prints the full plan (resolve, probe, rsync, spawn command) — use it first
     when anything is unusual.

## Landing (`--to auto|bb|herdr|tmux`)

After shipping, the target runs `agent-sessions spawn <cwd> <title> --backend <to> --agent
claude --resume <uuid> --url` itself. `auto` lets the target pick (herdr if running, else
tmux); name `bb`/`herdr`/`tmux` to force one.

- **Title convention**: `<target-host>/<dir>` (e.g. `my-server/myproject`), so the handed-off
  chat is distinguishable from its still-living source in the claude.ai list. Override with
  `--name` only if asked, and keep the machine prefix.
- **Model + effort carry over**: model is detected from the source jsonl (last real
  `message.model`) unless `--model`; effort is not stored per dialog, so it defaults to the
  live `$CLAUDE_EFFORT` only when teleporting the current session itself, else `--effort`.
- **Remote Control is ON by default** (spawn's default for Claude). `--no-remote-control` is
  only a warning for remote targets: spawn has no such flag, so the landed chat gets the
  target's configured RC behaviour. Include the printed URL in your report to the user.
- **Briefing = the spawn seed.** A short briefing (source machine, mode, uuid mapping, target
  cwd, "source lives on — commit and push", your `--note`) is shipped to
  `/tmp/teleport-brief-<uuid>.md` on the target and delivered as the spawn's
  `--prompt-file`. There is **no local pane-ack verification**; the output ends with
  `briefing delivered as the spawn seed (not pane-verified)`. To confirm, look at the new
  session (`ssh <host> agent-sessions ls`, or open the RC chat).

## Post-landing checklist (walk it EVERY handoff)

1. [ ] **Size gate**: per-dir breakdown shown, user chose the scope before any rsync.
2. [ ] **Landed**: `TELEPORTED: <uuid> -> <new> (...)` and `landed as '<title>' on <host>`
       printed; if spawn failed, the transcript is already shipped — retry the printed
       `ssh <host> "agent-sessions spawn ..."` line.
3. [ ] **Remote Control URL + title** (`<machine>/<dir>`) captured.
4. [ ] **Briefing** was the seed; anything left behind went into `--note`.
5. [ ] **Report to the user**: what moved, what didn't, how to attach (RC URL and
       `ssh <host>` + `agent-sessions ls`).

## Examples

```bash
# single project, repo clean
agent-sessions teleport preflight ~/dev/myproject
ssh my-server "cd ~/dev/myproject 2>/dev/null && git pull || gh repo clone <you>/myproject ~/dev/myproject"
agent-sessions teleport <uuid> my-server

# dirty / has .env
agent-sessions teleport rsync ~/dev/myproject my-server:~/dev/myproject
agent-sessions teleport <uuid> my-server --to herdr --note "datasets stayed on the Mac"

# same-machine relocation
agent-sessions teleport <uuid> localhost --target-cwd ~/dev/other
```

Reverse direction (server → Mac): run it on the server with the Mac as `<target-host>`; the
Mac needs `agent-sessions` + `claude` + `python3` too. Pull a project down with
`teleport rsync my-server:~/dev/myproject ~/dev/myproject`.

## What this does NOT do

- **Move secrets safely** — `.env` inside the tree comes along with rsync; Keychain,
  `~/.secrets/`, SSH agents do not. Say so before the transfer.
- **Recreate runtime artifacts** — `node_modules`, `.venv`, build dirs are excluded; run
  `npm install` / `pip install` on the target.
- **Sync over time** — one-shot moves; use git for ongoing sync.
- **Sync MCP configs or plugins** — Gmail/Drive from the Mac won't work on a Linux server.

## Network gotchas

- **`Connection closed by 198.18.x.x port 22`, x.x changing between attempts**: a fake-IP
  VPN/proxy on the source (Shadowrocket, clash, sing-box) answers DNS from its private
  `198.18.0.0/15` pool. The target is fine — use an ssh alias pinned to a **literal IP**
  (public or Tailscale `100.x`) or pause the proxy. Don't debug keys/sshd.
- **PATH lies over non-interactive ssh**: `ssh host 'command -v claude'` failing does not mean
  claude is missing; the transfer's probe checks `~/.npm-global/bin`, `~/.local/bin`,
  `/usr/local/bin`, `~/bin`.

## Warnings to surface before running

Source/target paths; approx size (`du -sh`); uncommitted state per project; which `.env`/
secrets travel; project needs beyond files; that MCP/plugins may differ on the target.
