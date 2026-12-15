# Teleport in agent-sessions — design

**Date:** 2026-12-15
**Repo:** `agent-sessions` (new home)
**Status:** approved approach + scope (full parity); builder-check pending

## Intent / why

`agent-sessions` already unifies the lifecycle of a Claude chat across backends —
`spawn`, `move <s> --to bb|herdr|tmux`, `reconnect`, `heal`, `branch` — all keyed
off the session's **Claude uuid** (its `.jsonl` transcript is the identity; bb/herdr/
tmux are just drivers). `claude-session-teleport` does the one thing that family is
missing — move a chat **between machines** — but it lives in a separate plugin, is
**tmux-only** on landing (its `--auto-spawn` hand-rolls `tmux new-session` +
`claude --resume` + `/remote-control` polling), and knows nothing about bb/herdr.

Folding teleport into `agent-sessions` makes cross-**machine** move a sibling of
cross-**backend** move: it reuses the existing adopt path (so it lands the chat on
**any** backend on the target — bb/herdr/tmux — with RC-naming, model carry and the
bb-project-by-git-remote matching all for free), and it lets the old plugin retire.

## Goals

- `agent-sessions teleport <session|uuid> <target-host>` moves a live Claude chat
  (and, with the helpers, its project) to another machine and lands it **adopted on
  a backend there** (`--to auto|bb|herdr|tmux`).
- **Full parity** with `claude-session-teleport`: `preflight`, `config-delta`,
  the copy+adopt itself, `rsync`, `exit-worktree`.
- **Reuse, don't duplicate**: landing routes through `agent-sessions spawn
  --resume` on the target (over ssh) for every backend, so the whole adopt layer
  (RC naming, model/effort carry, bb `provider_thread_id` repoint) is the code
  that already exists.
- The old `claude-session-teleport` is **frozen** with a "superseded by
  `agent-sessions teleport`" header; it is **not** a runtime dependency (every
  primitive is ported in).

## Non-goals

- Continuous / bidirectional sync (teleport is one-shot moves; git is the
  ongoing-sync path — carried from the old skill).
- Syncing out-of-tree secrets (Keychain, `~/.secrets/`, SSH keys, shell-profile
  values) — list by name, never auto-copy. Carried verbatim.
- Porting MCP/plugin **configs** beyond what `config-delta` already advises.
- Non-Claude agents. Teleport's identity model is the Claude `.jsonl` uuid; **Codex
  teleport is out of scope for v1** (note it in the skill; a follow-up can add the
  `~/.codex` rollout-id path, mirroring how `move` already discovers codex ids).

## Anti-goals

- The old pack becoming a required runtime dependency (the thing the user explicitly
  does not want). Primitives move **into** `agent-sessions`.
- Duplicating bb/herdr adoption logic instead of reusing `cmd_spawn`/the backend libs.

## Constraints (carried from claude-session-teleport, verified there)

- **Claude uuid is global per account.** Default `--clone` = new uuid + rewrite every
  occurrence in the jsonl + **strip `bridge-session` lines / `bridgeSessionId`** →
  source keeps working, target gets a fresh RC bridge. `--migrate` = same uuid, no
  strip → one session, most-recent RC activation wins (source archived).
- **cwd encoding is lossy** (every non-alnum → `-`). Never reverse it; read the
  authoritative cwd from the jsonl (last entry whose encoding matches the dir name,
  else last cwd seen). Resolve symlinks on the **target** (`/tmp`→`/private/tmp` bit
  everyone once).
- **Worktree-bound sessions refuse**: a session whose current cwd is under
  `.claude/worktrees/` can't be relocated by copying the jsonl (`--resume` replays
  `EnterWorktree` and re-chdirs). `teleport exit-worktree` drives the live session to
  `ExitWorktree` first; `--allow-worktree` overrides. Detection = live `/proc/<pid>/cwd`
  else transcript's last cwd; `~/.claude.json activeWorktreeSession` only enriches the
  message (it goes stale — not cleared on exit).
- **PATH lies over non-interactive ssh** — probe known claude install locations, not a
  bare `command -v`. (The target now needs **`agent-sessions`** on it too — add it to
  the prereq probe with a clear abort.)
- **Fake-IP VPN** (Shadowrocket etc.): `Connection closed by 198.18.x.x` with a
  *changing* IP = source-side DNS interception; use a literal-IP/tailscale alias. Keep
  this in the skill's network-gotchas.
- `agent-sessions` is **bash** (one `bin/agent-sessions` + `lib/*.sh` + small python
  heredocs). Keep that shape; the Bash tool on india is zsh, so test the CLI by
  invoking it, not by sourcing into an interactive shell.
- **Release discipline**: a skill/CLI change reaches installed plugins only after
  bump + tag `vX.Y.Z` + GitHub release (MINOR here — additive).

## Approaches considered

**How teleport comes in:**
- **(A, chosen) New home = agent-sessions; port the primitives in; freeze the old
  pack.** Cross-machine move becomes a first-class verb next to `move`. Old plugin
  gets a superseded header and no longer runs.
- (B, rejected) Upgrade `claude-session-teleport` in place to add `--backend`. Leaves
  the capability split across two plugins and duplicates backend adopt.
- (C, rejected) `agent-sessions teleport` shells out to the old `claude-teleport` CLI
  for the file move. Makes the "deprecated" pack a hard runtime dependency — exactly
  what the user ruled out.

**Landing mechanism:**
- **(chosen) Route every backend through `agent-sessions spawn --resume` on the
  target** (over ssh). One path; the adopt layer already exists; drops the old pack's
  hand-rolled tmux spawn + RC polling. Cost: `agent-sessions` must be on the target
  (coherent, since it's teleport's home now).
- (rejected) Keep the native tmux spawn for tmux and delegate only bb/herdr — two code
  paths, keeps dead tmux/RC-polling code, no upside once spawn is the target anyway.

## The shape (decided)

Command surface — nested under one verb (reserved helper words; anything else is a
session query):

```
agent-sessions teleport preflight <dir>…                      # run FIRST, on source
agent-sessions teleport config-delta <target-host>            # ~/.claude config diff over ssh
agent-sessions teleport <session|uuid> <target-host> \        # the copy + adopt
    [--to auto|bb|herdr|tmux] [--clone|--migrate] \
    [--target-cwd P] [--note T] [--no-remote-control] \
    [--allow-worktree] [--model M] [--effort E] [--name T] [--dry-run]
agent-sessions teleport rsync <src> <dst> [--yes]             # size-gated project move
agent-sessions teleport exit-worktree <session|uuid>          # drive live session out of a worktree
```

- **`--to` default = `auto`** (my call): herdr if its server runs on the target, else
  tmux; **bb only when asked** (matches `agent-sessions`' own `auto` and keeps bb
  opt-in). So Mac→india lands in herdr (india's rails; tmux self-heal is off there),
  india→Mac lands in tmux. This changes the old skill's always-tmux default — the point
  of the move.
- **Session resolution** reuses the existing `agent-sessions` matcher (title / tail /
  uuid), so you can teleport by the name you'd say, not only a raw uuid. Bare uuid still
  works. Current session = the usual "find my own jsonl" path.
- **Landing**: ship the (rewritten, for clone) jsonl + per-session memory to the
  target's `~/.claude/projects/<target-encoded-cwd>/`, then
  `ssh <host> "agent-sessions spawn <target-cwd> <title> --backend <to> --agent claude
  --resume <effective-uuid> [--model …] [--effort …] [--prompt-file <briefing>]"`.
  The handoff **briefing** rides in as the spawn's seed (`--prompt-file`).
- **Report**: whatever `spawn` returns — RC status/URL for claude herdr/tmux, the bb
  thread for bb. Keep the old post-spawn checklist (size gate shown, reachable
  address in the report, briefing acknowledged, what moved / what didn't).

## What's left to the builder

- Port the python heredoc primitives from `claude-session-teleport/lib/session-copy.sh`
  into an `agent-sessions` lib: `cwd_from_jsonl`, `detect_model`, worktree detection
  (`live_pid_cwd` + `worktree_for_uuid`), `encode_cwd`, the clone uuid-rewrite +
  bridge-strip, migrate passthrough, symlink-resolve-on-target.
- Port `preflight`, `config-delta`, `rsync` (keep the `RSYNC_CONFIRM_THRESHOLD_MB`
  size gate + `--yes`), `exit-worktree` as `teleport <helper>` subwords.
- Wire landing through `cmd_spawn` on the target over ssh; add `agent-sessions` to the
  prereq probe alongside `claude`/`python3`.
- Tests (the repo's existing test style); a `skills/session-teleport/SKILL.md` +
  `AGENTS.md` entry; freeze the old pack (superseded header, no code changes beyond the
  pointer); bump MINOR + tag + release.

## Builder-check resolutions (2026-12-15)

A fresh engineer read this doc against both codebases. Six points where a verbatim
port would go wrong — all settled here (my calls; the user reviews them):

1. **`exit-worktree` must be backend-aware, NOT a tmux port.** The old
   `exit-worktree.sh` is hard-wired to tmux (`list-panes` + pid-walk + `send-keys` +
   `capture-pane` idle-gate). India's sessions live in **herdr**, so a verbatim port
   silently never works there — and this is load-bearing safety. Decision: resolve the
   source session via the backend matcher, inject the `ExitWorktree` instruction through
   **that backend's send path** (`agent-sessions send`, which already abstracts
   herdr/bb/tmux), idle-gate per backend, and keep `/proc/<pid>/cwd` as the authoritative
   verify. Ported logic = the detection + the `/proc` verify; the *drive* is rebuilt on
   `agent-sessions send`.
2. **Landed chat keeps a machine prefix.** The repo's `make_title` is `rc_prefix + <dir>`
   with no target-machine component, but a **clone** (default) leaves the source alive, so
   without a prefix the landed chat is indistinguishable from its source in the claude.ai
   list — the exact footgun the old skill guarded with `<machine>/<dir>`. Decision:
   teleport **passes an explicit `--name <target-host>/<dir>`** by default (overridable
   with `--name`), preserving the old convention. (Convention worth the user's glance.)
3. **Full parity includes the dormant-uuid and same-machine (`localhost`) relocate
   modes.** The live matcher alone would drop them. Decision (follows from "full parity"):
   session resolution accepts a live session query **or a bare dormant uuid**, and the
   `localhost --target-cwd` pure-file-ops relocate (move a chat between dirs on one
   machine, no ssh) is ported. Worktree detection falls back to the transcript's last cwd
   when there's no live pid (already the old behavior).
4. **Briefing is delivered as the spawn seed; local ack-verification is dropped.** A
   one-shot over-ssh `spawn --prompt-file` returns once the seed is delivered, before any
   reply exists, and the source can't read the target's pane. Decision: the briefing rides
   as the seed (kept); the old "read pane tail to confirm acknowledgement" gate is
   **removed** (it cannot hold over one ssh spawn). Optional best-effort `ssh <host>
   agent-sessions send/read` to peek is a nicety, not a gate. The post-spawn checklist item
   changes from "briefing acknowledged" to "briefing delivered as seed".
5. **Effort default depends on self-vs-other.** Teleporting **yourself**, carry the live
   `$CLAUDE_EFFORT` (the old "migrate myself" assumption holds). Teleporting **another**
   session, effort isn't in its jsonl, so **omit `--effort`** (spawn/account default) unless
   the user passes `--effort`. Model is still auto-detected from the jsonl in both cases.
6. **Project `memory/` copy must not clobber the target's.** `~/.claude/projects/<enc>/memory/`
   is **per-cwd**, not per-session; a blind `rsync -a` overwrites a target that already has
   that project's memory. Decision: copy session-scoped files only, or merge
   non-destructively (never overwrite an existing target `memory/`); the builder picks the
   safe mechanism, but overwrite is out.
