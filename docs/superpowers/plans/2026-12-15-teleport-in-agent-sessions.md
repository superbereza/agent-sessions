# Teleport in agent-sessions — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add `agent-sessions teleport` — move a live Claude chat (and optionally its project) between machines, landing it adopted on any backend (bb/herdr/tmux) on the target — and freeze the standalone `claude-session-teleport` plugin.

**Architecture:** Risky jsonl transforms (clone uuid-rewrite + bridge-strip, cwd detect/encode, model detect, worktree-cwd test) live in a new importable, unit-tested `lib/teleport.py`. A new `lib/teleport.sh` (`cmd_teleport`, sourced by `bin/agent-sessions`) orchestrates: resolve session → decide/resolve target cwd → worktree guard → stage (clone via teleport.py) → copy files (localhost `cp` or ssh `rsync`, never clobbering target `memory/`) → land by running `agent-sessions spawn --resume` on the target over ssh. Source-side helpers (`preflight`/`config-delta`/`rsync`/`exit-worktree`) are subwords of `teleport`. Landing reuses the existing spawn adopt path, so RC-naming, model carry and bb project-matching come free.

**Tech Stack:** bash (`bin/agent-sessions` + `lib/*.sh`), python3 (`lib/teleport.py` + heredocs), pytest (new `tests/`), ssh/rsync, the existing `backend-{bb,herdr,tmux}.sh`.

**Spec:** `docs/superpowers/specs/2026-12-15-teleport-in-agent-sessions-design.md`

## Global Constraints

- Claude uuid is global per account → **`--clone` (default)** = new uuid + rewrite every occurrence + strip bridge state; **`--migrate`** = same uuid, no strip.
- cwd encoding is lossy (every non-alnum → `-`); never reverse it — read authoritative cwd from the jsonl; resolve symlinks on the **target**.
- A session whose current cwd is under `.claude/worktrees/` is **refused** (override `--allow-worktree`); exit it first via `teleport exit-worktree`.
- Landing routes through `agent-sessions spawn --resume` **on the target over ssh** for every backend; `--to` default = **`auto`** (herdr if its server runs, else tmux; bb only when asked).
- The target must have `agent-sessions` (+ `claude` logged in, `python3`) — probe before landing, abort with a clear message.
- Landed chat title defaults to **`<target-host>/<dir>`** (machine prefix), overridable with `--name`.
- Never overwrite an existing target project `memory/` (it is per-cwd, not per-session).
- `agent-sessions` is bash; python lives in `lib/teleport.py` + heredocs. Test by invoking the CLI (the Bash tool is zsh), not by sourcing.
- Release: MINOR bump + tag + GitHub release (`scripts/bump.sh`). Old-pack freeze is a separate commit+release in the `claude-session-teleport` repo.

## Review Focus

- **Bridge state survives a clone** — if any of the three forms (`type:bridge-session` line, `type:system`/`subtype:bridge_status` line, `bridgeSessionId` field) or a stray uuid reference is left, the cloned target hijacks the source's RC bridge. → Task 1 test asserts all three dropped + uuid replaced incl. a non-JSON line.
- **Lossy cwd encoding** — a cwd containing `/`, `.`, `_` must encode exactly as Claude does, or the landed jsonl sits where `--resume` can't find it. → Task 1 test on a path with mixed non-alnum.
- **Worktree-bound session relocated silently** — must refuse, not copy. → Task 2 guard test.
- **Target `memory/` clobbered** — copying into a target that already has that project's memory must not overwrite it. → Task 2 test.
- **`--migrate` accidentally runs the clone transform** — migrate must ship the jsonl byte-identical (same uuid, bridge intact). → Task 1/2 test.

---

### Task 1: `lib/teleport.py` — jsonl transforms + unit tests

**Files:**
- Create: `lib/teleport.py`
- Create: `tests/test_teleport_py.py`
- Create: `tests/conftest.py` (empty or `sys.path` shim so `import teleport` resolves `lib/`)

**Interfaces:**
- Produces (importable + via `python3 lib/teleport.py <sub> …`):
  - `encode_cwd(path: str) -> str` — `re.sub(r"[^A-Za-z0-9]", "-", path)`.
  - `detect_cwd(lines: Iterable[str], want_enc: str) -> str` — last entry whose `cwd` encodes to `want_enc`, else last `cwd` seen, else `""`.
  - `detect_model(lines: Iterable[str]) -> str` — last `assistant` entry's `message.model` skipping `"<synthetic>"`, else `""`.
  - `rewrite_clone(lines: Iterable[str], old_uuid: str, new_uuid: str) -> tuple[list[str], int, int]` — returns `(out_lines, kept, dropped_bridge)`; drops `type==bridge-session` and `type==system & subtype==bridge_status` lines, deletes `bridgeSessionId` keys, then string-replaces `old_uuid`→`new_uuid` on every surviving line (incl. lines that fail JSON parse).
  - `is_worktree_cwd(cwd: str) -> bool` — `"/.claude/worktrees/" in cwd`.
  - `__main__` dispatch: subcommands `encode-cwd <path>`, `detect-cwd <jsonl> <enc>`, `detect-model <jsonl>`, `rewrite-clone <jsonl> <old> <new>` (writes result to stdout, counts to stderr), `is-worktree-cwd <cwd>` (exit 0 if true). Port the logic from `claude-session-teleport/lib/session-copy.sh` (`cwd_from_jsonl`, `detect_model`, `encode_cwd`, the clone rewrite heredoc).

- [ ] **Step 1: Write the failing tests**

```python
import teleport

def test_encode_cwd_lossy_matches_claude():
    assert teleport.encode_cwd("/Users/x/dev/ai-auth_lib.v2") == "-Users-x-dev-ai-auth-lib-v2"

def test_detect_cwd_prefers_last_encoding_match():
    enc = teleport.encode_cwd("/home/u/p")
    lines = [ '{"cwd":"/old/path"}', '{"cwd":"/home/u/p"}', '{"cwd":"/tmp/wander"}' ]
    assert teleport.detect_cwd(lines, enc) == "/home/u/p"

def test_detect_model_skips_synthetic():
    lines = ['{"type":"assistant","message":{"model":"claude-opus-4-8"}}',
             '{"type":"assistant","message":{"model":"<synthetic>"}}']
    assert teleport.detect_model(lines) == "claude-opus-4-8"

def test_rewrite_clone_strips_all_bridge_forms_and_replaces_uuid():
    old, new = "11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"
    lines = [
        f'{{"type":"bridge-session","sessionId":"{old}"}}',
        '{"type":"system","subtype":"bridge_status"}',
        f'{{"type":"user","sessionId":"{old}","bridgeSessionId":"abc"}}',
        f'plain {old} not json',
    ]
    out, kept, dropped = teleport.rewrite_clone(lines, old, new)
    body = "".join(out)
    assert dropped == 2 and kept == 2
    assert old not in body and new in body
    assert "bridgeSessionId" not in body
    assert "plain 22222222-2222-2222-2222-222222222222 not json" in body

def test_rewrite_clone_is_not_run_for_migrate_is_caller_choice():
    # migrate ships bytes unchanged — guard that rewrite_clone at least preserves a
    # normal line's uuid only when asked (sanity: same old==new is a no-op replace)
    lines = ['{"type":"user","sessionId":"keepme"}']
    out, kept, dropped = teleport.rewrite_clone(lines, "unused", "unused")
    assert kept == 1 and dropped == 0

def test_is_worktree_cwd():
    assert teleport.is_worktree_cwd("/home/u/p/.claude/worktrees/wt-1")
    assert not teleport.is_worktree_cwd("/home/u/p")
```

- [ ] **Step 2: Run tests, verify they fail** — Run: `cd ~/dev/agent-sessions && INDIA_HEAVY_OK=1 python3 -m pytest tests/test_teleport_py.py -q`. Expected: FAIL (`ModuleNotFoundError: teleport` / functions undefined).
- [ ] **Step 3: Implement `lib/teleport.py`** with the five functions + `__main__` dispatch, porting the heredoc logic from `claude-session-teleport/lib/session-copy.sh`. `conftest.py` adds `lib/` to `sys.path`.
- [ ] **Step 4: Run tests, verify they pass.** Expected: PASS (6 tests).
- [ ] **Step 5: Commit** — `git add lib/teleport.py tests/ && git commit -m "teleport: jsonl transform core + unit tests"`

---

### Task 2: `agent-sessions teleport <session|uuid> localhost` — stage + copy (same-machine relocate)

**Files:**
- Create: `lib/teleport.sh` (`cmd_teleport` + arg parse + stage/copy; landing stub prints "localhost: no spawn" for now)
- Modify: `bin/agent-sessions` (source `lib/teleport.sh`; add `teleport) shift; cmd_teleport "$@" ;;` to dispatch; add usage lines)
- Create: `tests/test_teleport_cli.sh` (bash test harness, run under a temp `HOME`)

**Interfaces:**
- Consumes: `lib/teleport.py` subcommands (Task 1).
- Produces: `cmd_teleport` understanding `teleport <session|uuid> <target-host> [--to auto|bb|herdr|tmux] [--clone|--migrate] [--target-cwd P] [--note T] [--no-remote-control] [--allow-worktree] [--model M] [--effort E] [--name T] [--dry-run]`. This task implements target==`localhost` fully (pure file-ops relocate) and `--dry-run` plan rendering; remote landing is Task 3.
- Resolution: a bare uuid (36-char) is used as-is; otherwise reuse the repo's session matcher to resolve to a uuid+cwd. Source jsonl = newest `*.jsonl` under the source project dir, or `~/.claude/projects/<enc(source-cwd)>/<uuid>.jsonl`.
- Behavior ported from `session-copy.sh` lines ~155–430: decide `TARGET_CWD` (default rebase `/Users/<u>`→`/home/<u>`, else source cwd; `--target-cwd` overrides and relocates), resolve symlinks on target, worktree guard (refuse if `teleport.py is-worktree-cwd` on the live `/proc` cwd or last transcript cwd is true, unless `--allow-worktree`), stage (clone → `teleport.py rewrite-clone`; migrate → source jsonl as-is), copy jsonl to `~/.claude/projects/<enc(target-cwd)>/<effective-uuid>.jsonl`, copy `memory/` **only if the target project has none** (else skip with a warning).

- [ ] **Step 1: Write failing tests** (`tests/test_teleport_cli.sh`, invoked by pytest wrapper or a `bats`-free runner — a shell script that sets `HOME=$(mktemp -d)`, seeds a fake jsonl, runs the CLI, asserts with `grep`/file checks; exits non-zero on failure):

```bash
# test: clone localhost relocate writes a NEW-uuid jsonl with bridge stripped
#   seed $HOME/.claude/projects/-tmp-src/<OLD>.jsonl with a bridge line + a user line
#   run: agent-sessions teleport <OLD> localhost --target-cwd /tmp/dst --clone
#   assert: exactly one new file under -tmp-dst/, name != <OLD>.jsonl,
#           grep -L 'bridge-session' on it (absent), <OLD> absent in it
# test: migrate localhost keeps the uuid and the bridge line byte-for-byte
#   run with --migrate → file named <OLD>.jsonl, bridge line still present
# test: worktree guard refuses
#   seed a jsonl whose last cwd is /x/.claude/worktrees/w; run teleport … → exit!=0,
#   stderr mentions exit-worktree; with --allow-worktree → proceeds
# test: memory not clobbered
#   pre-create target memory/keep.md; source has memory/new.md;
#   after teleport, target memory/keep.md still present (not overwritten)
# test: --dry-run prints a plan and copies nothing
```

- [ ] **Step 2: Run, verify fail** — Run: `cd ~/dev/agent-sessions && INDIA_HEAVY_OK=1 bash tests/test_teleport_cli.sh`. Expected: FAIL (`teleport: unknown command` / `cmd_teleport: not found`).
- [ ] **Step 3: Implement** `lib/teleport.sh` `cmd_teleport` (localhost path + dry-run + guard + non-destructive memory), wire `bin/agent-sessions` dispatch + usage.
- [ ] **Step 4: Run, verify pass.** Expected: PASS (5 checks).
- [ ] **Step 5: Commit** — `git add lib/teleport.sh bin/agent-sessions tests/ && git commit -m "teleport: localhost relocate (stage+copy, worktree guard, memory-safe)"`

---

### Task 3: Remote landing — ship over ssh + adopt via `agent-sessions spawn`

**Files:**
- Modify: `lib/teleport.sh` (remote branch: ssh mkdir + rsync; prereq probe; land via `agent-sessions spawn --resume`)
- Modify: `tests/test_teleport_cli.sh` (dry-run assertions for the remote plan; prereq-probe message)

**Interfaces:**
- Consumes: Task 2 `cmd_teleport` (adds the `target != localhost` branch).
- Produces: for a remote target — `ssh <host> 'mkdir -p ~/.claude/projects/<enc>'`, `rsync -aP` the staged jsonl (+ memory if target lacks it), then land:
  `ssh <host> "agent-sessions spawn <target-cwd> <name> --backend <to> --agent claude --resume <effective-uuid> [--model <m>] [--effort <e>] [--prompt-file <briefing>] [--url]"`.
  `--to auto` is passed through to spawn (spawn already resolves herdr-else-tmux; bb only if `--to bb`).
  Name defaults to `<target-host>/<dir>`; briefing (handoff note: source machine, clone/migrate, what stayed behind via `--note`) is written to a temp file shipped as `--prompt-file`; `--no-remote-control` maps to spawn's flag; effort passed only when teleporting self OR `--effort` given (model always when detected).
- Prereq probe before landing: `ssh <host>` checks `agent-sessions`, `claude` (known install paths), `python3`; abort listing what's missing.

- [ ] **Step 1: Write failing tests** — extend `tests/test_teleport_cli.sh`:
```bash
# test: remote --dry-run renders the ssh rsync line AND the
#        `agent-sessions spawn <cwd> <host>/<dir> --backend auto --agent claude --resume <uuid>` line
#   (use target host "localhost-fake" with --dry-run so no real ssh runs; assert on printed plan text)
# test: name carries the machine prefix by default (grep '<host>/<dir>' in the dry-run plan)
# test: --migrate dry-run plan shows the SAME uuid on the spawn line
```
- [ ] **Step 2: Run, verify fail.** Expected: FAIL (remote plan lines absent / spawn line missing).
- [ ] **Step 3: Implement** the remote branch + prereq probe + landing call in `lib/teleport.sh`.
- [ ] **Step 4: Run, verify pass.**
- [ ] **Step 5: Commit** — `git commit -am "teleport: remote landing via ssh + agent-sessions spawn adopt"`

---

### Task 4: `teleport exit-worktree <session|uuid>` — backend-aware worktree exit

**Files:**
- Modify: `lib/teleport.sh` (`teleport exit-worktree` subword)
- Modify: `tests/test_teleport_cli.sh`

**Interfaces:**
- Consumes: the repo's session matcher + `backend` of the resolved session; `agent-sessions send` (existing) as the drive path; `teleport.py is-worktree-cwd`.
- Produces: `cmd_teleport` dispatches first arg `exit-worktree` → resolve the **live** session, confirm its cwd is under `.claude/worktrees/` (via `/proc/<pid>/cwd`, else skip with "not in a worktree"), inject the ExitWorktree instruction through `agent-sessions send <session> …` (NOT tmux send-keys — resolution #1), poll `/proc/<pid>/cwd` until it leaves the worktree path (bounded, ~30s), report the new cwd. Port the *intent* from `claude-session-teleport/lib/exit-worktree.sh` but replace the tmux drive with `agent-sessions send`.

- [ ] **Step 1: Write failing test** — `teleport exit-worktree` with no live session for the uuid prints a clear "no live session" error and exits non-zero; dispatch is recognized (not "unknown command"). (The happy path needs a live worktree session — assert the dispatch + the send-path command is built against the resolved backend, via a dry-run/echo shim.)
- [ ] **Step 2: Run, verify fail.** Expected: FAIL (`exit-worktree` treated as a session query).
- [ ] **Step 3: Implement** the subword + backend-aware drive.
- [ ] **Step 4: Run, verify pass.**
- [ ] **Step 5: Commit** — `git commit -am "teleport: backend-aware exit-worktree (drives via agent-sessions send)"`

---

### Task 5: Source-side helpers — `teleport preflight` / `rsync` / `config-delta`

**Files:**
- Modify: `lib/teleport.sh` (three subwords)
- Modify: `tests/test_teleport_cli.sh`

**Interfaces:**
- Produces three subwords, ported near-verbatim from `claude-session-teleport/lib/{preflight,rsync-project,config-delta}.sh`:
  - `teleport preflight <dir>…` — per project: git state + important gitignored files → recommend `clone` vs `rsync`.
  - `teleport rsync <src> <dst> [--yes]` — size-gated project move (keep `RSYNC_CONFIRM_THRESHOLD_MB`, default 200; abort with per-dir `du` breakdown until `--yes`; excludes build noise, keeps `.git/` + `.env*`).
  - `teleport config-delta <target-host>` — diff this machine's `~/.claude` config vs target over ssh.

- [ ] **Step 1: Write failing tests** — `teleport rsync` over a seeded dir above the threshold exits non-zero and prints a per-dir breakdown without `--yes`; `teleport preflight` on a clean temp git repo prints `recommend: clone`, on a dirty one prints `recommend: rsync`.
- [ ] **Step 2: Run, verify fail.**
- [ ] **Step 3: Implement** the three subwords (port the libs).
- [ ] **Step 4: Run, verify pass.**
- [ ] **Step 5: Commit** — `git commit -am "teleport: port preflight/rsync/config-delta source-side helpers"`

---

### Task 6: Skill doc + AGENTS.md + freeze the old plugin

**Files:**
- Create: `skills/session-teleport/SKILL.md`
- Modify: `AGENTS.md` (agent-sessions — add teleport to the cheat sheet + layout note)
- Modify (separate repo `~/dev/claude-session-teleport`): `skills/claude-session-teleport/SKILL.md`, `README.md`, `AGENTS.md` — add a "**Superseded by `agent-sessions teleport`**" header at the top with a one-line pointer; no code changes.

**Interfaces:** docs only; no code.

- [ ] **Step 1:** Write `skills/session-teleport/SKILL.md` — mirror the surviving guidance from the old SKILL.md (which-machine-am-I-on, pre-flight, clone-vs-migrate, worktree, network gotchas, post-spawn checklist with "briefing delivered as seed"), rewritten for the `agent-sessions teleport …` surface and the `--to` backends. Note Codex teleport is out of scope for v1.
- [ ] **Step 2:** Update agent-sessions `AGENTS.md` cheat sheet with the `teleport` lines and `lib/teleport.{sh,py}` in the layout.
- [ ] **Step 3:** Add the superseded header to the three old-pack docs (separate repo).
- [ ] **Step 4: Verify** — `grep -q 'agent-sessions teleport' skills/session-teleport/SKILL.md AGENTS.md` and `grep -qi 'superseded' ~/dev/claude-session-teleport/README.md`. Expected: all match.
- [ ] **Step 5: Commit** — agent-sessions repo: `git add skills/session-teleport AGENTS.md && git commit -m "teleport: skill doc + AGENTS cheat sheet"`. Old-pack repo (branch there): `git commit -am "docs: mark superseded by agent-sessions teleport"` (its own bump+release at finish).

---

## Finish

After Task 6 and the whole-branch review: in `agent-sessions`, `scripts/bump.sh <MINOR>` → commit → tag → GitHub release; in `claude-session-teleport`, a PATCH bump + release carrying only the superseded header. Then `/plugin update`.
