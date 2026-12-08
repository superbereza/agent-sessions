# `agent-sessions branch` — design

**Date:** 2026-12-08
**Status:** approved (owner: «давай тоже», 08.12)

## Intent & why

An agent running inside a session wants to **branch the conversation**: "make a
branch from you" → a new, separate chat that carries this conversation's history
up to now, so the owner can continue from that point while the original keeps
going untouched.

Today the only way to do this (for bb sessions) is bb's native `bb thread fork`,
which the owner's `fleetos-ai-sdlc` session used by hand — but that lands the new
thread **outside the agent-sessions registry** (not in `agent-sessions ls`, no
clean name). This command makes branching a **first-class, registered**
operation, so a forked chat looks and is managed like any other agent-sessions
session.

## Mechanism (what carries the history)

- **bb**: `bb thread fork <source>` copies the parent thread's full history into
  a new thread. This is the carrier — a plain `spawn` + a context seed does NOT
  carry the conversation (the seed is only a branch rule). So branch is a thin,
  **registering** wrapper over `bb thread fork`.
- **claude on tmux/herdr** (added v1.6.0): `claude --resume <uuid> --fork-session
  --session-id <newid>` copies the transcript into a new, pre-chosen session id.
  See the v1.6.0 update section below.

The original session is never touched: fork reads a snapshot; the original keeps
running. "Return to the original" = just stay in it (no resume needed), unlike
Claude Code's in-place `/branch`.

## Command

```
agent-sessions branch [<title>] [--from <session>] [--worktree] [--base <branch>]
                      [--seed <text> | --seed-file <f>]
                      [--prompt <text> | --prompt-file <f>] [--at <seq>]
```

- `<title>` — clean name for the new session (gets the `rc_prefix`, e.g.
  `dev-serv-in/<title>`). Omitted → derived as `<source-title>-branch`
  (never bb's ugly `(1) …` default — the owner specifically dislikes weird names).
- `--from <session>` — source to branch from (resolved like `send`/`kill`).
  **Default: the current session** — the bb thread this process runs in,
  read from `$BB_THREAD_ID`. Error if unset and no `--from`.
- `--worktree` — fork into a **fresh git worktree** environment
  (`bb thread fork --new-environment worktree`), optionally off `--base <branch>`
  (→ `--base-branch`). **Without it** the fork reuses the **source's cwd**
  (the discussion-branch case, e.g. zavod-harness-v2 — no worktree wanted).
- `--seed/--seed-file` → `--agent-context-seed` (persisted agent-only branch rule).
- `--prompt/--prompt-file` → the fork's first prompt (omit → idle fork, waits for
  the owner).
- `--at <seq>` → `--source-seq-end` (fork at a past turn instead of the tip).

## Flow (bb)

1. Resolve source thread id: `--from` via `bb_resolve`; else `$BB_THREAD_ID`.
2. Look up the source's registry entry (by thread_id) for `cwd`, `project_id`,
   `provider`; fall back to `bb thread show --json` if absent.
3. Title: given (→ `make_title`) or `<source-title>-branch`.
4. `bb thread fork <src> --title <title> --json` plus:
   - env: `--worktree` → `--new-environment worktree` [`--base-branch <base>`];
     else `--environment <source-cwd>`.
   - `--agent-context-seed`, `--prompt*`, `--source-seq-end` when provided.
5. Parse the new thread id, its `projectId`, and environment path from `--json`.
6. **Register** it: `_bb_reg_put <title> <new-cwd> <new-tid> <new-pid> <provider> ""`
   (uuid empty — a fresh fork has no Claude session id until its first turn; it is
   backfilled by `ls`/move the same way adopt handles it).
7. Print: `BRANCH: <title>  (bb thread <tid>)  forked from <src>` and, for a
   worktree, the new path.

## Approaches considered

- **Thin wrapper over `bb thread fork` + register** (chosen) — bb already does the
  history copy and even worktree creation (`--new-environment worktree`); we add
  the registry entry + clean naming + current-session default. Minimal, and it
  directly closes the "мимо реестра" gap that motivated the request.
- **Re-implement forking in agent-sessions** (rejected) — pointless; bb's fork is
  the only thing that carries history for a bb thread.
- **spawn + context seed** (rejected) — loses the parent conversation.

## Update (v1.6.0, 2026-12-08) — claude herdr/tmux branching added

The "future" item above is now implemented. A **claude** session on **herdr or
tmux** branches via `claude --resume <uuid> --fork-session --session-id <newid>`:
`--fork-session`/`--session-id` are threaded through `lib/agents.sh`
(`agent_claude_args`, behind `OPT_fork`/`OPT_session_id`), and the new id is
pre-generated (`uuid4`) so the fork is registered immediately — verified
empirically that claude honours the given `--session-id` and writes `<newid>.jsonl`
with a copy of the transcript, leaving the source `.jsonl` intact.

- Resolution: `cmd_branch` resolves the source via `resolve_any`; a bb source →
  `bb_branch`, a claude source → `_branch_claude` (reads source params via
  `_move_info`, computes the target cwd — a new worktree via `_make_worktree` or the
  source cwd — then `cmd_spawn`). Current-session default: `$BB_THREAD_ID` → bb, else
  `$HERDR_PANE_ID` → herdr; a current tmux session errors, pointing at `--from`.
- Backend is forced to the **source's** backend (NOT `pick_backend` auto — inside a
  bb session that would pick bb, which can't host a claude `--fork-session`).
- `--seed`/`--at` stay bb-only (no equivalent in the claude fork — it carries the
  whole transcript to the tip); they are silently ignored for a claude source.
- `auto`/`none` model/effort placeholders are stripped before the claude launch
  (as `move` does), so the fork doesn't get a bogus `--model auto`.

## Non-goals

- codex branching (no fork primitive) — error.
- Cross-backend branch (fork a bb thread into tmux, etc.) — `move` territory; not here.

## Verification

The repo has no test harness (bash CLI). Verify **end to end** against a live bb
session: branch this session into a throwaway chat, assert it (a) is a real fork
(carries history), (b) shows in `agent-sessions ls` with the clean name, (c) is
reachable via `send`; then clean it up (archive + deregister). Document the run.
