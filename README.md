# agent-sessions

A skill + CLI that spawns, messages and closes **coding-agent sessions** — **Claude Code**, **Codex**,
or any CLI agent — in **[herdr](https://herdr.dev)**, **tmux**, or **bb** ([getbb.app](https://getbb.app)).
Agent and backend are two independent choices from one settings file. Claude sessions show up as a
Remote Control chat on your phone; other agents are reached through herdr or tmux. Migration skills
move a machine's work without losing a conversation: **tmux-to-herdr** (tmux → herdr),
**sessions-to-bb** (plain Claude Code or Codex → bb), **session-teleport** (a chat to another machine),
and **machine-to-server** (all of a machine's chats to a server).

Successor of [claude-remote-launcher](https://github.com/superbereza/claude-remote-launcher)
(Claude-only; still available in [claude-session-suite](https://github.com/superbereza/claude-session-suite)).

The skills are wired up for **Claude Code, Cursor, Codex, Gemini and OpenCode** from one source.

## Install

```text
/plugin marketplace add superbereza/agent-sessions
/plugin install agent-sessions@agent-sessions
```
Shell CLI (optional, e.g. on a server): `git clone … && ./scripts/install.sh` → `~/.local/bin/agent-sessions`.

## Usage

```bash
agent-sessions spawn ~/dev/myproject                         # Claude (default agent)
agent-sessions spawn ~/dev/myproject review --agent codex --prompt-file task.md
agent-sessions spawn ~/dev/repo --model opus --prompt "fix the failing tests"
agent-sessions ls                                            # every backend, every agent
agent-sessions send review "anything else in the diff?"      # from/reply header added
agent-sessions kill review
agent-sessions heal                                          # herdr: restore flags after a herdr restart
agent-sessions agents                                        # which agents are known here
agent-sessions config show
```

## Agents × backends

| | herdr | tmux |
|---|---|---|
| **claude** | `herdr agent start --kind claude`, Remote Control chat, heal | `cc—<title>`, Remote Control chat |
| **codex** | `herdr agent start --kind codex`, heal | `cx—<title>` |
| **any CLI** (`[agents.<name>] command = …`) | `--kind` if herdr knows it, else a plain pane command | `<name>—<title>` |

Each agent is a small profile in `lib/agents.sh` (executable, launch flags from `permission_mode` /
`model` / `effort`, resume, folder pre-trust, ready / blocked-dialog patterns, quit command). Each
backend is one file `lib/backend-<name>.sh` with the same contract. Adding either is one function set
or one file.

## Settings

`~/.config/agent-sessions/config.toml` — `agent-sessions config init` writes
[`config.example.toml`](config.example.toml) (the author's defaults). Precedence: built-in default <
file < `AGENT_SESSIONS_<KEY>` env < flag. Top level: `backend`, `default_agent`, `rc_prefix`,
`message_header`, `herdr_bin`; per agent `[agents.<name>]`: `permission_mode`, `model`, `effort`,
`bin`, `extra_args`, and for custom agents `command`, `herdr_kind`, `ready_regex`, `exit_cmd`.

Permission modes: claude `bypass` / `auto` / `acceptEdits` / `default` / `plan`; codex `bypass`
(`--dangerously-bypass-approvals-and-sandbox`) / `auto` (`-s workspace-write -a on-request`) /
`read-only` / `default`.

## How spawn works

1. Folder created if missing; title = `rc_prefix` + name; folder pre-trusted for the agent
   (`~/.claude.json` / `~/.codex/config.toml`).
2. herdr: `workspace create` + `agent start <name> --kind <agent> -- <flags>` (launch parameters saved
   to `~/.config/agent-sessions/herdr-sessions.json` for `heal`). tmux: `new-session` + the command,
   ready = the agent's TUI pattern.
3. Claude: Remote Control named at launch (`--remote-control "<title>"`), confirmed via the state file.
4. If a startup dialog is on screen, stop and show it; otherwise send the seed prompt as one paste.

## Requirements

`python3`; tmux and/or herdr ≥ 0.9; the agents themselves (`claude` ≥ 2.1.51 for Remote Control,
`codex`, …).

## Uninstall

`./scripts/uninstall.sh` removes the `~/.local/bin/agent-sessions` symlink.
