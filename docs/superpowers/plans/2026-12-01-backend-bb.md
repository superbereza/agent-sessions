# backend-bb Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a `bb` (getbb.app) backend to agent-sessions so sessions can be spawned in / adopted into bb, driven, and moved between bb/herdr/tmux.

**Architecture:** New `lib/backend-bb.sh` implements the backend contract over the `bb` CLI (`bb project create`, `bb thread spawn|tell|list|archive|delete|wait`). Adoption of an existing Claude session is a **live edit of the bb thread's `events` rows** (`provider_thread_id` + `data.providerThreadId` → the Claude uuid); bb re-reads them at the next turn — no restart. A new `move` command is a thin wrapper over per-backend adopt.

**Tech Stack:** bash + python3 (sqlite3 stdlib for the `events` edit), the `bb` CLI, existing `lib/herdr_helper.py` registry (`reg_load`/`reg_save`).

**Spec:** `docs/superpowers/specs/2026-12-01-backend-bb-design.md`

## Global Constraints
- bash + python3 only; no new deps. Mirror the style of `lib/backend-herdr.sh`.
- Backend contract (verbatim, top of `lib/backend-tmux.sh`): `<b>_spawn ABS_PATH TITLE SHOW_URL PROMPT` · `<b>_ls` · `<b>_resolve QUERY` (rc 1 none, rc 2 ambiguous) · `<b>_send ID TEXT FROM` · `<b>_kill ID` / `<b>_kill_all` · `<b>_refresh ID` · `<b>_self_close` · `<b>_whoami`.
- Provider map: `claude`→`claude-code`, `codex`→`codex`; any other `$AGENT` on bb → hard error.
- Adopt edits `events` **only while the thread is idle** (`bb thread wait <id> --status idle` first). Never restart `bb-app` for adopt.
- Invariant: **one uuid is driven by one backend at a time** (`--resume` holds a lock) — `move` stops the source before adopting on the target.
- bb is **opt-in for spawning** (auto still picks herdr), but **joins the auto search** for ls/send/kill/resolve when the bb server is up.
- Tests run on india against the live bb service (tailnet `:3443`, local `:38886`); prefix `INDIA_HEAVY_OK=1` only if the heavy-guard trips on a `bb` call.
- Release discipline: a skill/payload change ships only after `scripts/bump.sh <v>` → commit → tag → GitHub release (see AGENTS.md maintainer note).

## Review Focus
- **bb server down** during any bb op → fail fast with a clear message, not a hang/opaque trace. (Task 1 `backend_available`; Task 2 guards.)
- **Adopt cwd mismatch** — the uuid's `.jsonl` is not under the thread's cwd project dir → `claude --resume` can't find it; warn at adopt time. (Task 5.)
- **Same uuid, two backends** — `move` must stop/archive the source before adopting on the target. (Task 7.)
- **Duplicate project for one cwd** — find-or-create must reuse an existing project whose path == cwd, not make a second. (Task 2.)
- **Unsupported agent on bb** (`--agent goose --backend bb`) → clear "bb supports claude|codex only". (Task 2 via `bb_provider_of`.)
- **Registry coexistence** — bb entries share `herdr-sessions.json`; `heal`/`reconnect`/`heal-plan` (herdr/RC-only, iterate `pane`/`workspace`) must **skip `backend=="bb"`** entries, and treat an **absent** `backend` as `herdr` (back-compat for the 23 existing entries). (Task 2.)

---

### Task 1: Backend scaffolding + availability + wiring

**Files:**
- Create: `lib/backend-bb.sh`
- Modify: `bin/agent-sessions` (source line after `backend-herdr.sh`; `backend_available`, `pick_backend`, `search_backends`, error strings)

**Interfaces:**
- Produces: `bb_provider_of AGENT` → echoes `claude-code`|`codex`; rc1 + stderr for others. `_bb_cli_ok` → rc0 if `bb` on PATH and `:38886` listening. All `bb_*` contract fns (stubs for now).

- [ ] **Step 1 — Smoke (fails first):** with bb up, `agent-sessions --backend bb ls` must not error with "unknown backend". Run: `agent-sessions --backend bb ls; echo rc=$?`. Expected now: FAIL (`unknown backend 'bb'`).
- [ ] **Step 2 — Implement** `lib/backend-bb.sh`: `bb_provider_of`, `_bb_cli_ok`, and empty-but-present `bb_spawn/_ls/_resolve/_send/_kill/_kill_all/_refresh/_self_close/_whoami` (each echoes a "not yet implemented" to stderr, rc1). Source it in `bin/agent-sessions` after line 346.
- [ ] **Step 3 — Wire selection** in `bin/agent-sessions`: `backend_available` add `bb) command -v bb >/dev/null && ss -tlnH 2>/dev/null | grep -q ':38886' ;;`. `pick_backend` case: add `bb) echo bb ;;` and extend the die list to `auto, tmux, herdr, bb`. `search_backends` auto branch: append `backend_available bb && echo bb`. Update "install tmux or herdr" strings to mention bb.
- [ ] **Step 4 — Verify:** `agent-sessions --backend bb ls` → no "unknown backend" (prints the stub message); `agent-sessions ls` with bb up lists a `## bb` section. Expected: PASS.
- [ ] **Step 5 — Commit** `feat(bb): backend scaffold + availability wiring`.

### Task 2: `bb_spawn` — new session (find-or-create project, spawn thread, register)

**Files:**
- Modify: `lib/backend-bb.sh`
- Modify: `lib/herdr_helper.py` (make `heal-plan` + the `recon-of`/reconnect iterations skip `backend=="bb"`; absent `backend` ⇒ herdr)

**Interfaces:**
- Consumes: `bb_provider_of` (Task 1); registry via `python3 lib/herdr_helper.py reg-put/reg-get/reg-del` (same helper the herdr backend uses).
- Produces: `_bb_find_or_create_project ABS_PATH` → echoes `proj_…` (reuses one whose `path==ABS_PATH` from `bb project list --json`, else `bb project create --name <basename> --root ABS_PATH --json`). `bb_spawn ABS_PATH TITLE SHOW_URL PROMPT` → spawns a bb thread, records `{backend:"bb", agent, title, cwd, thread_id, project_id, provider, uuid:""}` in the registry; on `SHOW_URL` prints the tailnet thread link.

- [ ] **Step 1 — Smoke (fails):** `agent-sessions spawn <scratch-repo> bbsmoke --backend bb --agent claude --prompt 'Reply READY, no tools'` then assert `bb thread list --json` contains a thread titled `bbsmoke`. Expected now: FAIL (stub).
- [ ] **Step 2 — Implement** `_bb_find_or_create_project` (match path in `bb project list --json`; else create) and the non-adopt `bb_spawn`: resolve provider via `bb_provider_of $AGENT` (hard-error on unsupported); `bb thread spawn --project <pid> --environment ABS_PATH --provider <prov> --title TITLE --prompt PROMPT [--model "$OPT_model"] --permission-mode auto --json`; parse `id`; write the registry entry.
- [ ] **Step 3 — Guard:** if `_bb_cli_ok` fails, `die "bb server not reachable (:38886)"` before any bb call.
- [ ] **Step 4 — Registry coexistence:** in `lib/herdr_helper.py`, guard the `heal-plan` and `recon-of`/reconnect iterations to `continue` on entries with `ent.get("backend") == "bb"` (absent ⇒ herdr). Smoke: with a bb entry present, `agent-sessions heal --dry-run` lists only herdr sessions and does not mention the bb one; it must not error.
- [ ] **Step 5 — Verify:** the spawn smoke passes; a second spawn in the **same** cwd reuses the same `proj_…` (assert project count didn't grow); `heal --dry-run` clean. Expected: PASS.
- [ ] **Step 6 — Commit** `feat(bb): bb_spawn + find-or-create project + registry (heal skips bb)`.

### Task 3: `bb_send` / `bb_ls` / `bb_resolve`

**Files:** Modify: `lib/backend-bb.sh`

**Interfaces:**
- Consumes: registry entries from Task 2.
- Produces: `bb_resolve QUERY` → thread id (match QUERY against our registry titles/ids/thread_ids; rc1 none, rc2 ambiguous). `bb_ls` → prints our bb threads (title · id · status) by joining registry thread_ids against `bb thread list --json`. `bb_send ID TEXT FROM` → `bb thread tell ID "TEXT"`.

- [ ] **Step 1 — Smoke (fails):** against the Task-2 thread: `agent-sessions send bbsmoke 'Reply with OK'` then `bb thread output <id>` contains a new turn; `agent-sessions ls` shows `bbsmoke`. Expected now: FAIL (stubs).
- [ ] **Step 2 — Implement** the three fns.
- [ ] **Step 3 — Verify:** send delivers (thread status cycles idle→…→idle, output grows); `ls` lists it; `resolve bbsmoke` prints its id; an ambiguous prefix returns rc2. Expected: PASS.
- [ ] **Step 4 — Commit** `feat(bb): send/ls/resolve`.

### Task 4: `bb_kill` / `bb_kill_all`

**Files:** Modify: `lib/backend-bb.sh`

**Interfaces:**
- Produces: `bb_kill ID` → `bb thread archive ID` (`--hard`/`$OPT_hard` → `bb thread delete ID`) and remove the registry entry. `bb_kill_all` → iterate our registry bb threads.

- [ ] **Step 1 — Smoke (fails):** `agent-sessions kill bbsmoke` then `bb thread show <id>` reports archived and the registry no longer lists it. Expected now: FAIL.
- [ ] **Step 2 — Implement** both.
- [ ] **Step 3 — Verify:** archived + deregistered; `--all` on `--backend bb` archives every registered bb thread. Expected: PASS.
- [ ] **Step 4 — Commit** `feat(bb): kill/kill_all (archive, --hard delete)`.

### Task 5: Adopt — `bb_spawn --resume <uuid>` via on-the-fly identity repoint

**Files:** Modify: `lib/backend-bb.sh`

**Interfaces:**
- Consumes: `bb_spawn` (Task 2).
- Produces: `_bb_repoint_identity THREAD_ID UUID` → live-edits that thread's `events` (`provider_thread_id` col + `replace(data, oldUuid, UUID)`) via `python3 -I` + `sqlite3`, DB `~/.bb/bb.db`; no restart. Adopt path in `bb_spawn`: when `$OPT_resume` set, after spawn `bb thread wait <id> --status idle`, read the fresh uuid from the `thread/identity` event, call `_bb_repoint_identity`, store `uuid=$OPT_resume` in the registry. (SQL exactly as in the design doc §"The how" step 4.)

- [ ] **Step 1 — Smoke (fails):** pick a throwaway existing uuid Y whose `.jsonl` is under `<cwd>`. `agent-sessions spawn <cwd> bbadopt --backend bb --agent claude --resume Y --prompt 'Reply OK'`; then assert the thread's newest `events.provider_thread_id == Y` (query bb.db). Expected now: FAIL.
- [ ] **Step 2 — Implement** `_bb_repoint_identity` + the adopt branch.
- [ ] **Step 3 — cwd-mismatch guard:** if `~/.claude/projects/<encoded cwd>/<uuid>.jsonl` is absent, warn to stderr (`adopt: no transcript for <uuid> under <cwd> — bb will start it fresh`) but proceed.
- [ ] **Step 4 — Verify:** after a follow-up `send`, a live `claude --resume Y` process appears (ps) **or** the new turn's `events.provider_thread_id == Y`; Y's `.jsonl` gets the appended turn (in-place, no new file). Expected: PASS.
- [ ] **Step 5 — Commit** `feat(bb): adopt existing Claude session via on-the-fly identity repoint`.

### Task 6: `bb_refresh` / `bb_self_close` / `bb_whoami`

**Files:** Modify: `lib/backend-bb.sh`

**Interfaces:**
- Produces: `bb_refresh ID` → print the bb thread URL (`$BB_APP_URL` or tailnet `:3443` + `bb thread open`-style path). `bb_self_close` / `bb_whoami` → print "not supported on the bb backend (a bb thread is not a PTY this process runs in)", rc1.

- [ ] **Step 1 — Smoke (fails):** `agent-sessions refresh bbadopt` prints an `https://…:3443` URL. Expected now: FAIL.
- [ ] **Step 2 — Implement** the three.
- [ ] **Step 3 — Verify:** refresh prints the URL; self_close/whoami print the clear message with rc1. Expected: PASS.
- [ ] **Step 4 — Commit** `feat(bb): refresh url + self_close/whoami stubs`.

### Task 7: `move <session> --to bb|herdr|tmux`

**Files:** Modify: `bin/agent-sessions` (new `cmd_move` + dispatch + usage)

**Interfaces:**
- Consumes: `resolve_session` (existing), each backend's `_kill`/`_spawn`, the registry uuid.
- Produces: `cmd_move QUERY --to TARGET`: resolve QUERY → its backend + uuid + cwd + title; refuse if uuid unknown; `<src>_kill <id>` (archive/stop, not delete); then `OPT_backend=TARGET OPT_resume=<uuid> cmd_spawn <cwd> <title>` (adopt on target). Prints the new session's locator.

- [ ] **Step 1 — Smoke (fails):** `agent-sessions move bbadopt --to herdr` then the session appears as a herdr pane (`agent-sessions --backend herdr ls`) and is gone from bb (`--backend bb ls`). Expected now: FAIL (no `move`).
- [ ] **Step 2 — Implement** `cmd_move` + dispatch `move) …` + usage line. Enforce: stop source **before** adopting target (the one-uuid-one-backend invariant).
- [ ] **Step 3 — Verify:** move bb→herdr, then herdr→bb; each time exactly one live driver exists for the uuid; content continues (resume works). Expected: PASS.
- [ ] **Step 4 — Commit** `feat: move <session> --to bb|herdr|tmux`.

### Task 8: Docs + release

**Files:** Modify: `skills/agent-sessions/SKILL.md`, `AGENTS.md`, `VERSION`; run `scripts/bump.sh`

- [ ] **Step 1 — Docs:** add the `--backend bb` spawn/adopt path, the `move` verb, and the four trade-offs (bb-UI-not-RC; adopt is a live edit, no restart; no prior scrollback until backfill; current account) to SKILL.md + the AGENTS.md cheat sheet.
- [ ] **Step 2 — Verify docs:** `agent-sessions --help` usage includes `move` and `--backend …|bb`.
- [ ] **Step 3 — Release:** `scripts/bump.sh <next-minor>` → commit → tag `vX.Y.0` → GitHub release (per AGENTS.md maintainer note). MINOR (new feature, back-compatible).
- [ ] **Step 4 — Commit/tag/release** `feat(bb): backend + move — release vX.Y.0`.
