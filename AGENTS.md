# agent-sessions — agent guide

Spawn, message and close **coding-agent sessions** (Claude Code, Codex, any CLI agent) in **herdr**
or **tmux** (or **bb** — getbb.app threads). Agent and backend come from
`~/.config/agent-sessions/config.toml` (`default_agent`, `backend = auto`). Claude sessions appear
as a Remote Control chat on the user's device. Migration skills: **tmux-to-herdr** (tmux → herdr),
**sessions-to-bb** (plain Claude Code or Codex → bb), **session-teleport** (a chat to another machine/cwd),
**machine-to-server** (all of a machine's chats to a server).

- **Claude Code / Cursor / Codex** — [`skills/agent-sessions/SKILL.md`](skills/agent-sessions/SKILL.md),
  [`skills/tmux-to-herdr/SKILL.md`](skills/tmux-to-herdr/SKILL.md),
  [`skills/sessions-to-bb/SKILL.md`](skills/sessions-to-bb/SKILL.md),
  [`skills/session-teleport/SKILL.md`](skills/session-teleport/SKILL.md),
  [`skills/machine-to-server/SKILL.md`](skills/machine-to-server/SKILL.md) (via `.claude-plugin/`,
  `.cursor-plugin/`, `.codex-plugin/`).
- **Gemini** — reads this file (`gemini-extension.json` → `contextFileName: AGENTS.md`).

Requires `python3`, tmux and/or herdr, and the agents you run.

## Cheat sheet

```bash
agent-sessions spawn <path> [name] [--agent claude|codex|<name>] [--prompt T | --prompt-file F] [--model M] [--effort E] [--project ID|NAME]
#   --project: bb backend only — target project (default: grouped by git remote; set it for repos with no remote)
agent-sessions ls                              # every backend, every agent
agent-sessions send [--raw] [--force] <session> <text…>  # message a LIVE session (from/reply header); tmux: refuses unless the agent's empty input line is on screen (--force skips the check)
agent-sessions kill <session> | --all          # close (processes included)
agent-sessions move <session> --to bb|herdr|tmux [--keep-rc]  # re-adopt elsewhere; carries model; clean-disconnects the RC chat (--keep-rc = leave it ghosting)
agent-sessions branch [title] [--from <s>] [--worktree [--base B]] [--seed T|--prompt T]  # fork a conversation (carries history) into a NEW registered chat; original untouched (bb + claude herdr/tmux)
agent-sessions rename <session> <new-name> [--no-relaunch]  # rename a session's title (bb: instant; herdr claude: relaunches to rename the live RC chat unless --no-relaunch; herdr codex/tmux: instant)
agent-sessions move --self --to bb|herdr|tmux [name] [--keep-rc]  # move the CURRENT session (detached mover — runs off-pane)
agent-sessions self-close                      # from INSIDE a session: deregister from claude-keep + close itself
agent-sessions teleport <uuid> <target-host|localhost> [--to auto|bb|herdr|tmux] [--clone|--migrate] [--target-cwd P] [--note T] [--name T] [--model M] [--effort E] [--allow-worktree] [--force] [--dry-run]  # move a Claude or Codex chat (+ Claude memory) to another machine/cwd; default clone = new uuid + bridge strip
agent-sessions teleport preflight <dir>…       # SOURCE-side: git state + gitignored files → clone vs rsync
agent-sessions teleport rsync <src> <dst> [--dry-run] [--delete] [--exclude-from F] [--yes]  # size-gated project copy (>200 MB needs --yes)
agent-sessions teleport config-delta <host>    # diff ~/.claude settings (marketplaces/plugins/hooks/MCP) vs target
agent-sessions teleport exit-worktree <session|uuid> [--dry-run]  # drive a live session out of a git worktree before teleporting
agent-sessions refresh <session>               # Claude: fresh Remote Control URL (same chat)
agent-sessions reconnect <session> | --all     # Claude: release stale RC chat + relaunch → fresh named chat under the CURRENT account (after an account switch)
agent-sessions heal [--dry-run]                # herdr: restore launch flags after a herdr restart (auto-reconnects all on a claude.ai account change)
agent-sessions agents | config show
agent-sessions --backend tmux|herdr|bb <cmd>   # bb (getbb.app) = opt-in; a thread in bb's web UI, not an RC chat
```

## Layout

`bin/agent-sessions` = core (settings, arg parsing, dispatch). `lib/agents.sh` = agent profiles
(claude, codex, generic). `lib/backend-tmux.sh`, `lib/backend-herdr.sh`, `lib/backend-bb.sh`
(+ `lib/herdr_helper.py`) = backends with one contract (top of `lib/backend-tmux.sh`).
`lib/autoresolve.sh` = a table of startup-prompt rules (`scope|pattern|keys`) the launcher uses
to auto-dismiss things that eat keystrokes or block a spawn (oh-my-zsh update prompt, agent
modals) — **add a rule = add a line** to `_autoresolve_rules`. `lib/teleport.sh` (+ `lib/teleport.py`
jsonl transforms) = `agent-sessions teleport` (skill: [`skills/session-teleport/SKILL.md`](skills/session-teleport/SKILL.md);
Claude + Codex; memory is Claude-only). `lib/config.py` loads settings.

## Maintainer note

Changing a skill or its payload? It reaches installed plugins **only after a release** —
`scripts/bump.sh <v>` → commit → tag `vX.Y.Z` → GitHub release → `/plugin update`. A commit on
`main` alone propagates nothing (Claude/Codex cache plugins by version string). Full rule and the
MAJOR/MINOR/PATCH guidance: the `skill-builder` skill, §7.
