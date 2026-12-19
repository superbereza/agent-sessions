# Codex teleport (full parity) + sessions-to-bb Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Teleport a Codex session across machines with full clone+migrate parity, and rename `claude-code-to-bb` → `sessions-to-bb` (agent-agnostic), without changing the shipped Claude teleport behaviour.

**Architecture:** Add an agent dimension to `lib/teleport.{sh,py}`. Session resolution auto-detects agent by which store holds the id (`~/.claude/projects/*/<id>.jsonl` = claude; `~/.codex/sessions/**/rollout-*-<id>.jsonl` = codex). The Claude code paths stay byte-for-byte; Codex gets sibling branches: a codex clone transform (replace exact session_id + rebase meta cwd, no bridge), a codex target path (`~/.codex/sessions/<Y/M/D>/rollout-<ts>-<id>.jsonl`), `--agent codex` landing, `codex` in the prereq probe, and no `memory/` copy (Codex has none under the Claude projects tree).

**Tech Stack:** bash (`bin/agent-sessions` + `lib/*.sh`), python3 heredocs/`lib/teleport.py`, pytest + bash CLI tests. ssh/rsync for remote landing.

**Spec:** docs/superpowers/specs/2026-12-19-codex-teleport-and-sessions-to-bb-design.md

## Global Constraints

- **Do not change the Claude teleport path's behaviour.** Codex is an added branch; every existing Claude test must still pass. The Claude clone transform (`rewrite_clone`, bridge-strip) is untouched.
- `agent-sessions` is **bash**; keep the one `bin/agent-sessions` + `lib/*.sh` + python-heredoc shape. The Bash tool here runs **zsh** — test the CLI by invoking it, not by sourcing.
- Running pytest / heavy commands is gated: prefix `INDIA_HEAVY_OK=1`. The repo's python tests run under `.venv/bin/python -m pytest`.
- ssh command construction must stay injection-safe — reuse the existing `printf %q` discipline in `_tp_remote`.
- **Codex clone safety:** replace only the **exact 36-char session_id**; Codex `turn_id`s share the time prefix but are distinct — a full-id string replace must not touch them (assert in a test).
- Codex has **no Remote Control bridge** — no bridge-strip, and `--no-remote-control` stays a no-op note.
- Release discipline: a skill/CLI change reaches installed plugins only after bump + tag `vX.Y.Z` + GitHub release (MINOR — additive). This release also carries the already-merged `machine-to-server` skill.

## Review Focus

- **Clone id collision:** a cloned Codex rollout where the new id partially matches a `turn_id` prefix, or where some embedded occurrence of the old id is missed → a corrupt/unresumable session. Test: clone rewrite replaces session_id everywhere it stands alone and leaves distinct turn_ids intact.
- **Resume can't find a cloned session:** target has no `session_index.jsonl` row for the new id → `codex resume <newid>` fails. Spike (Task 1) pins whether a scan suffices; the remote/localhost paths must match that finding.
- **Stale cwd in meta:** `payload.cwd` / `runtime_workspace_roots` still point at the source path after landing → the resumed agent works in the wrong tree. Test: codex clone rebases both to the target cwd.
- **Agent mis-detection:** an id that exists in neither store, or (hypothetically) both, must error or resolve deterministically, never silently teleport the wrong thing. Test: resolution picks claude when only the claude store has it, codex when only codex has it, errors when neither.
- **Claude regression:** the agent branch accidentally alters the Claude path. Test: the existing Claude CLI + pytest suites pass unchanged.

---

## Task 1: Spike — confirm Codex clone resume end-to-end

**Files:**
- Create: `docs/superpowers/specs/2026-12-19-codex-teleport-SPIKE.md` (findings only; no production code)

Goal: answer the two design risks against a real target before writing the clone paths.

- [ ] **Step 1:** Pick a dormant Codex rollout (`~/.codex/sessions/**/rollout-*.jsonl`); copy it to a temp file with a freshly generated UUIDv4/v7 replacing the exact old session_id on every line, and the meta `payload.cwd` + `runtime_workspace_roots` rebased to an existing local dir.
- [ ] **Step 2:** Place it at `~/.codex/sessions/<today Y/M/D>/rollout-<new-ts>-<newid>.jsonl` on a target you control (localhost is fine for the spike). Do NOT add a `session_index.jsonl` row yet.
- [ ] **Step 3:** Run `codex resume <newid>` (non-interactively if possible — try `codex exec resume <newid> "say ok"`; else a short interactive resume) and record: did it load, did it recall prior context, what cwd did it use.
- [ ] **Step 4:** If it fails to resolve, append a `session_index.jsonl` row `{id,thread_name,updated_at}` and retry; record whether that fixes it.
- [ ] **Step 5:** Write the findings to the SPIKE doc: (a) index row needed? (b) is meta-cwd rebase sufficient or is there a second embedded path? (c) exact target filename convention codex accepts. Commit.

Deliverable: a findings note that pins the clone mechanism. Tasks 2/4/5 consume it.

## Task 2: `teleport.py` — Codex clone transform + helpers + tests

**Files:**
- Modify: `lib/teleport.py`
- Test: `tests/test_teleport_py.py`

**Interfaces:**
- Produces: `rewrite_clone_codex(lines: Iterable[str], old_id: str, new_id: str, new_cwd: str|None) -> (out_lines, kept)` — replaces the exact `old_id` with `new_id` on every line; on the `type=="session_meta"` line, sets `payload.session_id`/`payload.id` to `new_id` and, when `new_cwd` is given, sets `payload.cwd=new_cwd` and `payload.runtime_workspace_roots=[new_cwd]`. No bridge logic.
- Produces: `detect_codex_cwd(lines) -> str` — the meta line's `payload.cwd` (else "").
- New `main` subcommands: `rewrite-clone-codex <file> <old> <new> [<new_cwd>]`, `detect-codex-cwd <file>`.

- [ ] **Step 1: Write failing tests** in `tests/test_teleport_py.py`:
```python
def test_codex_clone_replaces_session_id_everywhere_but_not_turn_ids():
    old="01a27fb7-5e19-7092-8a90-75a5e767d805"; new="01b00000-0000-7000-8000-000000000000"
    turn="01a27fb7-63ff-70d3-b8a2-14d9fc1122bd"   # shares prefix, distinct id
    meta='{"type":"session_meta","payload":{"session_id":"%s","id":"%s","cwd":"/old","runtime_workspace_roots":["/old"]}}'%(old,old)
    ev='{"type":"event_msg","payload":{"turn_id":"%s","session_id":"%s"}}'%(turn,old)
    out,kept=teleport.rewrite_clone_codex([meta,ev], old, new, "/new")
    import json
    m=json.loads(out[0]); e=json.loads(out[1])
    assert m["payload"]["session_id"]==new and m["payload"]["id"]==new
    assert m["payload"]["cwd"]=="/new" and m["payload"]["runtime_workspace_roots"]==["/new"]
    assert e["payload"]["turn_id"]==turn        # distinct turn id untouched
    assert e["payload"]["session_id"]==new
    assert kept==2

def test_codex_clone_without_new_cwd_keeps_meta_cwd():
    old="01a27fb7-5e19-7092-8a90-75a5e767d805"; new="01b00000-0000-7000-8000-000000000000"
    meta='{"type":"session_meta","payload":{"session_id":"%s","id":"%s","cwd":"/old","runtime_workspace_roots":["/old"]}}'%(old,old)
    out,_=teleport.rewrite_clone_codex([meta], old, new, None)
    import json; m=json.loads(out[0])
    assert m["payload"]["cwd"]=="/old"

def test_detect_codex_cwd():
    meta='{"type":"session_meta","payload":{"session_id":"x","cwd":"/home/u/p","runtime_workspace_roots":["/home/u/p"]}}'
    assert teleport.detect_codex_cwd([meta])=="/home/u/p"
```
- [ ] **Step 2:** Run them, verify they fail (functions not defined).
- [ ] **Step 3:** Implement `rewrite_clone_codex` and `detect_codex_cwd` in `lib/teleport.py`; wire the two `main` subcommands. Full-line string replace of `old_id`→`new_id` (safe per the constraint); JSON-aware only for the meta line's payload fields; non-JSON lines pass through with the string replace.
- [ ] **Step 4:** Run tests → PASS; run the whole `tests/test_teleport_py.py` → all green.
- [ ] **Step 5:** Commit.

## Task 3: `teleport.sh` — agent auto-detection in session resolution

**Files:**
- Modify: `lib/teleport.sh` (the `cmd_teleport` resolve block, ~lines 325-335)
- Test: `tests/test_teleport_cli.sh`

**Interfaces:**
- Produces: a local `agent` (`claude`|`codex`) set during resolution; `src_jsonl` points at the Claude transcript or the Codex rollout accordingly; `src_cwd` detected via `detect-cwd` (claude) or `detect-codex-cwd` (codex). Consumed by Tasks 4 and 5.

- [ ] **Step 1: Write failing CLI tests** (`tests/test_teleport_cli.sh`): with a fake `$HOME` holding only a Codex rollout for `<id>`, `teleport <id> localhost --dry-run` resolves `agent=codex` and names the rollout as the source; with only a Claude transcript, resolves `agent=claude`; with neither, errors "not a session uuid … in ~/.claude or ~/.codex". (Assert on dry-run plan text.)
- [ ] **Step 2:** Run → fail (codex ids currently rejected at line 327-328).
- [ ] **Step 3:** Implement: after the uuid-shape check, look for `~/.claude/projects/*/<uuid>.jsonl` → `agent=claude`; else `~/.codex/sessions/**/rollout-*-<uuid>.jsonl` (newest) → `agent=codex`, `src_jsonl=<that file>`; else die with the both-stores message. For codex set `src_cwd=$(_TP_PY detect-codex-cwd "$src_jsonl")`. Keep the Claude branch exactly as-is. The worktree guard stays Claude-only (codex rollouts aren't under `/.claude/worktrees/`, so `is-worktree-cwd` is naturally false — leave the guard, it no-ops for codex).
- [ ] **Step 4:** Run the new + existing CLI tests → all PASS.
- [ ] **Step 5:** Commit.

## Task 4: `teleport.sh` — Codex localhost relocate

**Files:**
- Modify: `lib/teleport.sh` (`cmd_teleport` localhost branch, ~lines 356-409)
- Test: `tests/test_teleport_cli.sh`

**Interfaces:**
- Consumes: `agent` from Task 3, `rewrite-clone-codex`/`detect-codex-cwd` from Task 2.

- [ ] **Step 1: Write failing CLI tests:** codex `teleport <id> localhost --target-cwd /abs --dry-run` shows the codex target path (`~/.codex/sessions/.../rollout-*-<newid>.jsonl`) and `uuid: <id> -> <newid>`; real (non-dry) localhost clone of a fixture codex rollout produces a new rollout file whose meta has the new id + rebased cwd; `--migrate` keeps the id.
- [ ] **Step 2:** Run → fail.
- [ ] **Step 3:** Implement a codex arm in the localhost branch: target dir `~/.codex/sessions/$(date +%Y/%m/%d)`, filename `rollout-$(date +%Y-%m-%dT%H-%M-%S)-<id>.jsonl`; clone via `rewrite-clone-codex "$src_jsonl" "$uuid" "$new_uuid" "$tgt_cwd"`, migrate via `cp -p`; refuse-existing + `--force` as in the Claude arm; no `memory/` handling for codex. Per the Task 1 finding, add a `session_index.jsonl` row only if the spike showed it's required. Resume hint line: `codex resume <newid>`.
- [ ] **Step 4:** Run new + existing CLI tests → PASS.
- [ ] **Step 5:** Commit.

## Task 5: `teleport.sh` — Codex remote landing

**Files:**
- Modify: `lib/teleport.sh` (`_tp_remote`, ~lines 79-150)
- Test: `tests/test_teleport_cli.sh`

**Interfaces:**
- Consumes: `agent` (Task 3), codex transform (Task 2), Task 1 finding.

- [ ] **Step 1: Write failing CLI tests** (dry-run only — no real ssh): codex `teleport <id> <host> --dry-run` plan shows target `~/.codex/sessions/<Y/M/D>/rollout-*-<newid>.jsonl`, the spawn line with `--agent codex --resume <newid>`, and the probe checking `codex` (not only claude). Claude dry-run plan is unchanged.
- [ ] **Step 2:** Run → fail.
- [ ] **Step 3:** Implement the codex arm in `_tp_remote`: remote path under `~/.codex/sessions/<Y/M/D>/`; probe `for b in agent-sessions codex python3`; spawn `--agent codex`; clone via `rewrite-clone-codex`; skip the `memory/` logic for codex; keep `printf %q` ssh-safety and the `_TP_STAGE` trap. Gate agent-specific bits on `$agent`; keep the Claude arm byte-identical in behaviour. Model carry: omit for codex (codex uses its own config) unless `--model` was passed.
- [ ] **Step 4:** Run new + existing CLI tests → PASS.
- [ ] **Step 5:** Commit.

## Task 6: sessions-to-bb rename + Codex docs across skills

**Files:**
- Rename: `skills/claude-code-to-bb/` → `skills/sessions-to-bb/` (git mv), update `name:`/title/description
- Modify: `skills/session-teleport/SKILL.md`, `skills/machine-to-server/SKILL.md` (add Codex sections), `AGENTS.md`, `README.md`

- [ ] **Step 1:** `git mv` the skill dir; update frontmatter `name: sessions-to-bb`, title, and description (agent-agnostic triggers: Claude **and** Codex → bb). Validate YAML.
- [ ] **Step 2:** Add a Codex section to `sessions-to-bb`: discovery via `~/.codex/sessions/**/rollout-*.jsonl` (mtime) + process scan (no pid→id state file like Claude's); adopt via `agent-sessions move <live> --to bb` or `spawn --backend bb --agent codex --resume <id>`; note the asymmetry honestly.
- [ ] **Step 3:** Add a short "Codex" note to `session-teleport` and `machine-to-server`: teleport now accepts a Codex session id (auto-detected); clone+migrate both work; `--to` lands it on a backend (no RC for codex). Reference the id source (`~/.codex/sessions`).
- [ ] **Step 4:** Update `AGENTS.md` + `README.md`: rename the `claude-code-to-bb` references to `sessions-to-bb` and adjust the one-line summary (Claude + Codex).
- [ ] **Step 5:** `claude plugin validate .` passes; all skills discovered. Commit.

## Self-review notes

- Codex "clone" semantics assume `codex resume` resolves a raw UUID by scanning `~/.codex/sessions/` (design spike signal); Task 1 confirms before Tasks 4/5 rely on it — if an index row is needed, Tasks 4/5 add exactly one.
- Worktree/exit-worktree stays Claude-only by design (Codex has no `.claude/worktrees/` concept); not a gap.
- `config-delta` stays Claude-oriented (`~/.claude/settings.json`); Codex config migration is out of scope (note only).
