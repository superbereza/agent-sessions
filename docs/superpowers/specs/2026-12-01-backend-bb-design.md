# backend-bb — a bb (getbb.app) backend for agent-sessions

**Date:** 2026-12-01 · **Status:** design, awaiting approval · **Owner:** superbereza

## Intent / why
Make **bb (getbb.app)** a first-class home for agent sessions in agent-sessions, so the
owner can *"ask sessions to rise"* in bb — spawn **new** sessions that live in bb's web UI
(tailnet `:3443`), and **port existing** Claude sessions into bb — all through the same
`agent-sessions` verbs he already uses for herdr/tmux.

Proven mechanism (reverse-engineered + tested live, 2026-12-01): bb's claude-code provider
spawns the real `claude` CLI with `--resume <providerThreadId>` / `--session-id`, and
`providerThreadId` **is the Claude session uuid**, recorded in the `events` table as a
`thread/identity` event (column `provider_thread_id` + `data.providerThreadId`, propagated to
every later event; stored **nowhere else** in bb.db). Repointing those rows to an existing
uuid → bb resumes that session **in place** (verified: turn appended to the real `.jsonl`,
no fork). That is the adoption primitive.

## Goals
- `agent-sessions spawn <cwd> <title> --backend bb [--agent claude|codex] [--prompt…] [--model…] [--effort…]`
  → create a bb thread in `<cwd>` and record it in the registry.
- `--resume <uuid>` (adopt): create the bb thread on `<cwd>` and repoint its identity to the
  existing Claude uuid → bb drives the existing session.
- `send` / `ls` / `kill` / `resolve` operate on bb threads via the `bb` CLI.
- Backend chosen per-spawn (`--backend bb`) or via config (`backend = bb`), same as herdr/tmux.

## Non-goals / anti-goals
- **Not** replacing herdr/tmux — bb is an **additional** backend; herdr stays the default.
- **Not** reproducing Claude Remote-Control phone-chats for bb sessions — bb sessions are
  driven in **bb's own UI** (`:3443`). (This is the deliberate trade-off of choosing bb.)
- **Not** backfilling an adopted session's prior scrollback into bb's event-log (the
  `--session-mirror` fidelity step). v1 adopts the **live** session — the agent keeps full
  context (claude reads the `.jsonl`), but bb's UI shows only turns **since** adoption.
  History backfill is a later, optional add-on.
- **Not** auto-migrating the whole fleet — porting is an explicit per-session action.

## Constraints
- bb must be running (systemd `bb-app.service`, tailnet `:3443`).
- `bb thread spawn` **requires** `--project`; `bb project create --root <path>` makes one.
- A bb thread is **not** a PTY we are "inside" → `self_close`/`whoami` have no clean bb meaning.
- **Adopt needs cwd match**: `claude --resume <uuid>` finds the `.jsonl` under the project dir
  keyed by cwd, so the bb thread's environment cwd must equal the session's original cwd.
- bb uses the machine's authenticated provider (currently the **Toma** claude.ai account).

## Approaches considered
- **A — port-bridge only** (adopt existing sessions). Rejected as the whole scope: the owner
  wants to spawn **new** sessions in bb too.
- **B — full `lib/backend-bb.sh`** (**chosen**): bb as a third backend — spawn-new + adopt +
  send/ls/kill, with adopt folded into `spawn --resume`.
- **C — phased A→B**: same end state as B; B is built so adopt is just one spawn path.

## The how (decided)
New `lib/backend-bb.sh` implementing the backend contract
(`_spawn _ls _resolve _send _kill _kill_all _refresh _self_close _whoami`):

- **`bb_spawn ABS_PATH TITLE SHOW_URL PROMPT`**
  1. provider from `$AGENT`: `claude`→`claude-code`, `codex`→`codex`.
  2. find-or-create project: match `ABS_PATH` in `bb project list --json`; else
     `bb project create --name <basename> --root ABS_PATH --json`.
  3. `bb thread spawn --project <pid> --environment ABS_PATH --provider <prov> --title TITLE
     --prompt PROMPT [--model …] --permission-mode auto --json` → `thr_…`.
  4. **adopt** (resume uuid set): `bb thread wait <thr> --status idle` → `_bb_repoint_identity
     <thr> <uuid>`: a **live edit of the idle thread's `events`** (`provider_thread_id` col +
     `replace(data,oldX,uuid)`), then a **per-thread `bb thread stop <thr>`** to release that
     thread's warm runtime. bb re-derives the providerThreadId from `events` at the start of
     the next turn, so a freshly-spawned thread (whose runtime is still warm from its first
     turn) needs the `stop` for the edit to take; **no GLOBAL restart** — other threads are
     untouched. **Confirmed empirically (2026-12-01):** without the per-thread stop the warm
     runtime kept the old session and bb started a *third* fresh uuid; with it, the next turn
     ran `claude --resume <uuid>` and appended to the real transcript in place (no fork). The
     adopt flow therefore spawns with a throwaway initial prompt, repoints, stops, then
     delivers the user's real prompt to the resumed session.
  5. SHOW_URL → print the bb thread link (`:3443` + `bb thread open`), not an RC url.
- **`bb_ls`** → `bb thread list --json`, filtered to **our** threads by registry `thread_id`
  (not a title heuristic); print title · id · status.
- **`bb_resolve QUERY`** → match QUERY against our registry titles/ids → thread id; rc 1 none,
  rc 2 ambiguous.
- **`bb_send ID TEXT FROM`** → `bb thread tell ID TEXT`.
- **`bb_kill ID`** → `bb thread archive ID` (soft); `--hard` → `bb thread delete ID`.
  **`bb_kill_all`** → iterate our registry bb threads.
- **`bb_refresh ID`** → print the bb thread URL (no RC to re-issue).
- **`bb_self_close` / `bb_whoami`** → **not supported on bb** (a session isn't attached to a
  bb thread as a PTY); stub returning a clear "not supported on bb backend" message. (If a
  bb-launched agent later exposes `BB_THREAD_ID`, revisit.)

Supporting changes:
- **Registry** (`herdr-sessions.json`): bb entries store
  `{agent, title, cwd, backend:"bb", project_id, thread_id, uuid, params}`.
- **Backend selection**: config `backend` and a `--backend` flag accept `bb`; source
  `backend-bb.sh` like the others; dispatch routes to `bb_*` when backend=bb.
- **`heal`**: for bb entries, **no-op** — bb's server persists and resumes its own threads on
  restart (unlike herdr, which resumes panes bare). Document this.

## Reversibility — the session is never captive, and `move` generalizes
A session's canonical form is the Claude **`.jsonl`** (uuid + cwd), owned by **claude**.
bb / herdr / tmux are interchangeable **drivers** (`claude --resume <uuid>`), so a session
moves between them freely and losslessly — it is never trapped in bb.

This makes a first-class verb natural: **`agent-sessions move <session> --to bb|herdr|tmux`**
— close/stop the session on its current backend, then `spawn … --resume <uuid>` (adopt) on the
target. Uniform across all three backends because each is just a `--resume <uuid>` driver; the
registry already stores the uuid. The one invariant: **never drive the same uuid from two
backends at once** (`--resume` holds a lock) — `move` stops the source before adopting on the
target. (bb→herdr even restores the phone RC-chat, since herdr adopt re-exposes RC.)
`move` is a thin wrapper over the per-backend adopt primitive and can land right after the bb
backend.

## What's left to the builder
- Confirm `bb thread list --json` fields and that `archive`/`delete` take the id as shown.
- Confirm the `tell`-path picks up the live `events` edit the same way the `retry`-path did
  (verified on-the-fly). ~~Restart-free adopt~~ — **resolved**: live edit of an idle thread,
  no restart.
- `move <session> --to bb|herdr|tmux` as a thin wrapper over per-backend adopt (optional v1.1).
- `--backend` flag plumbing if only `backend=` config exists today.
- A smoke test: spawn → send → ls → kill a bb thread on a scratch repo; and an adopt test
  (spawn + repoint to a throwaway existing uuid, assert `claude --resume <uuid>` fires).
- Skill docs (SKILL.md / AGENTS.md): the `--backend bb` path + the bb-UI-vs-RC trade-off;
  version bump + release per skill-release-discipline.

## Known trade-offs the owner should keep in mind
- bb sessions are **not** phone RC-chats — they live in bb's UI (`:3443`).
- Adopt is a **live `events` edit of an idle thread — no restart, no disruption** to other
  threads (confirmed on-the-fly). A full `bb-app` restart *would* error any **mid-turn** thread
  (→ `error`, recoverable with `bb thread retry`); adopt avoids restarting entirely.
- Adopted sessions show **no prior scrollback** in bb's UI until the optional mirror/backfill.
- Bound to the **current** claude.ai account (Toma) like the rest of the fleet.
