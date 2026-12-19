# Codex teleport (full parity) + sessions-to-bb rename — design

**Date:** 2026-12-19
**Repo:** `agent-sessions`
**Status:** approach + scope chosen (owner: full clone+migrate parity; rename claude-code-to-bb → sessions-to-bb); builder-check pending
**Extends:** `docs/superpowers/specs/2026-12-15-teleport-in-agent-sessions-design.md` (which set Codex teleport as a v1 non-goal — this lifts it)

## Intent / why

`agent-sessions teleport` moves a **Claude** chat between machines; `move --to bb` and the bb
backend already handle **Codex** (discover the id from `~/.codex`, adopt via `--provider codex`,
verified 2026-12-02). Two gaps the owner wants closed:

1. **Codex teleport** — cross-machine move of a Codex session, full parity with Claude
   (`--clone` and `--migrate`). Today `lib/teleport.*` is Claude-hardwired.
2. **sessions-to-bb** — the `claude-code-to-bb` skill is Claude-only; make it agent-agnostic
   (Claude + Codex) and rename it. Codex→bb already works in the CLI; this is discovery + docs.

## Goals

- `agent-sessions teleport <id> <host>` works when `<id>` is a **Codex session id** (not only a
  Claude uuid): `--clone` (new rollout id, source keeps running) and `--migrate` (same id, source
  archived), landing via `agent-sessions spawn --backend <to> --agent codex --resume <id>`.
- Source resolution auto-detects agent: a Claude uuid (`~/.claude/projects/*/<uuid>.jsonl`) vs a
  Codex session id (`~/.codex/sessions/**/rollout-*-<id>.jsonl`). Both bare-id and live-session
  queries resolve.
- `machine-to-server` and `session-teleport` skills document the Codex path once it works.
- Rename `claude-code-to-bb` → `sessions-to-bb`; add a Codex discovery + adopt section
  (`move --to bb` / `spawn --backend bb --agent codex --resume <id>`).

## Non-goals

- Changing the Claude teleport path (it stays as shipped; Codex is an added branch).
- Codex Remote Control (Codex has no RC bridge — nothing to strip or re-create; `--to` picks
  herdr/tmux/bb for landing, not an RC chat).
- bb-side codex changes (already works).

## Codex rollout format (observed)

- Path: `~/.codex/sessions/YYYY/MM/DD/rollout-<ISO-ts>-<session_id>.jsonl`.
- Line 0 `type: session_meta`, `payload.session_id` == `payload.id` == the session uuid, plus
  `cwd` and `runtime_workspace_roots: [<cwd>]`, `originator`, `cli_version`.
- The session_id is a UUIDv7 (time-ordered). `turn_id`s share only the time prefix but are
  distinct uuids → a full 36-char string replace of the exact session_id does NOT collide with
  turn ids (same safety as the Claude clone rewrite).
- Sibling state: `~/.codex/session_index.jsonl`, `~/.codex/history.jsonl`, `archived_sessions/`.

## Approach

**Clone transform (`teleport.py`, new `rewrite_clone_codex`):** replace the exact old session_id
with a freshly generated id on every line (meta `session_id`+`id` included); no bridge concept
(Codex has none). Rebase `cwd` / `runtime_workspace_roots` in the meta line to the target cwd
(the lossy-encoding lesson: resume honors the launch cwd, but stale meta paths are a footgun —
rewrite them). **Migrate:** ship the rollout byte-identical (same id).

**Landing path (`teleport.sh`):** branch by resolved agent.
- Source read dir: Claude `~/.claude/projects/<enc>/`; Codex `~/.codex/sessions/<Y/M/D>/`.
- Target file: Codex must land under `~/.codex/sessions/<Y/M/D>/rollout-<ts>-<id>.jsonl` (keep a
  valid rollout name; the date dir can be today's).
- Prereq probe adds `codex` to the target binary check when the agent is codex.
- Spawn: `--agent codex --resume <id>` (spawn already builds `codex resume <id>`).

**Risk resolution (read-only spike, 2026-12-19):**
1. **Index row needed for a cloned id?** — **Almost certainly no.** `~/.codex/session_index.jsonl`
   held 1782 rows against 3537 rollout files, so the index is an incomplete name cache (`thread_name`
   + `updated_at`), not the resolver. `codex resume --help`: *"Session id (UUID) or session name.
   UUIDs take precedence if it parses."* → a raw UUID resolves by scanning `~/.codex/sessions/` for
   `rollout-*-<id>.jsonl`; the index is for the name picker. So a cloned rollout placed in the
   sessions tree under a new UUID should resume with no index write. **Build does ONE end-to-end
   confirmation** (clone → place → `codex resume <newid>` loads with history); if it somehow needs a
   row, append one `{id,thread_name,updated_at}` — keep this as the only fallback.
2. **cwd in meta** — confirm resume honors the launch cwd and that rewriting `payload.cwd` +
   `runtime_workspace_roots` in the meta line is sufficient (no second embedded source path). Verify
   in the same end-to-end check.

## Session resolution (auto-detect agent)

A bare `<id>`: look for `~/.claude/projects/*/<id>.jsonl` → claude; else
`~/.codex/sessions/**/rollout-*-<id>.jsonl` → codex; else error. A live-session query resolves via
the existing matcher (which already knows the agent). Claude uuids and Codex UUIDv7 can both be
36-char — detection is by **which store holds it**, not by the string shape.

## sessions-to-bb (rename + agent-agnostic)

- `git mv skills/claude-code-to-bb skills/sessions-to-bb`; update `name:`, title, description
  (triggers for both agents), and cross-refs (AGENTS.md, README.md, agent-sessions SKILL).
- Discovery: keep the `~/.claude/sessions/*.json` scan for Claude; add a Codex scan —
  live Codex via process match + newest `~/.codex/sessions/**/rollout-*.jsonl` per cwd (no
  pid→id state file exists for Codex), dormant via rollout mtime. Adopt: `move <live> --to bb`
  (auto-discovers the codex id) or `spawn --backend bb --agent codex --resume <id>`.
- Note the asymmetry honestly: Claude has a per-pid state file; Codex is discovered from rollouts
  + process scan.

## What's left to the builder

- Spike the two Codex-resume risks on a real target FIRST; let the findings shape the clone path.
- `teleport.py`: `rewrite_clone_codex` + unit tests (id replace, meta cwd rebase, turn-id safety).
- `teleport.sh`: agent-detect in resolution; codex read/stage/land branch; codex in the probe;
  date-dir rollout naming on the target.
- Rename + agent-agnostic `sessions-to-bb`; update both teleport skills' Codex sections.
- Tests in the repo's style (pytest + bash CLI). Release MINOR + tag + release.

## Sequencing

Merge the open **machine-to-server** PR (#5, correct Claude feature) first so this work branches
from a main that already has it, then do this as one branch → one release (covers Codex teleport,
both teleport-skill Codex sections, and the sessions-to-bb rename).
