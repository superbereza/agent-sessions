# Session archival for agent-sessions — design

Date: 2026-11-23
Status: design, pending owner approval

## Intent and why

Two standing pains on the india workbench:

1. **No reliable registry of parked sessions.** Today it's a hand-maintained markdown
   shelf (`~/dev/HERDR-SESSIONS.md`): it drifts from reality the moment a session is
   raised or closed outside the script, and it carries no live status.
2. **RAM pressure from many live sessions.** 30–50 agent panes can be live at once; the
   box goes to swap. Relief has been manual — a human pausing idle sessions by hand,
   repeatedly.

This feature adds a **session-archival capability inside `agent-sessions`**: one
always-accurate inventory of sessions (live + parked), the ability to **archive** a
session (kill its process to free RAM while keeping its transcript) and **restore** it
fully, plus an optional memory-pressure auto-reap. attic
(`TheThoughtagen/attic`, MIT) is the **reference design**, not a dependency — it is
pinned to herdr protocol 19 (ours is 22) and is Claude-only; we reuse its proven model
(resumable gate, `resume_argv` manifest, non-destructive restore, pin/snooze) and
reimplement it in agent-sessions so it is engine-agnostic and speaks our herdr natively.

The conversation lives in the transcript on disk
(`~/.claude/projects/<cwd-encoded>/<uuid>.jsonl`); archiving never touches it. Archive =
"turn the process off, the paper is intact"; restore = "turn the process back on against
the same paper" + `heal` re-attaches Remote Control.

## Goals

- A **single, always-accurate inventory** of sessions, owned by agent-sessions; it
  replaces `HERDR-SESSIONS.md`.
- **Manual `archive` / `restore`** that never loses a conversation (transcript on disk +
  a resumability gate before any process is killed).
- **Restore reachable from the phone** — a tailnet page with a Restore button per parked
  session (the owner's primary entry point is the Remote Control app / tailnet dashboards,
  not the server CLI).
- **Memory-pressure auto-reap**, present but **OFF by default** (soak via dry-run), with
  `pin`/`snooze` guards and a minimum-idle floor.
- **Restore composes with the existing `heal`** to bring back the RC chat title,
  permission mode and model (a bare `--resume` drops them).
- **Engine-agnostic seam**: backend-specific raw ops + agent-specific resumability live
  behind the existing `lib/backend-*.sh` / `lib/agents.sh` contracts. v1 implements only
  the **herdr backend + Claude agent**; tmux and codex are stubs/future work.

## Non-goals (v1)

- tmux and codex **archival implementations** — only the seam, with honest
  "not implemented yet" / "can't verify resumability" stubs.
- **Transparent auto-restore from the RC app on tap.** Not feasible: Remote Control needs
  a live process, and tapping a dead chat on the phone sends the server no "wake" signal.
  Restore is an explicit act (tailnet page button, or a message to a live session).
- **Event-driven reap** (a herdr plugin hooking `pane.agent_status_changed`) — ruled out
  by the engine-agnostic goal (tmux has no events) and to avoid re-coupling agent-sessions
  to herdr.

## Anti-goals (failure even if it "works")

- A session the owner stepped away from for a day **silently vanishing from the phone**
  while the box has RAM to spare. → pressure-only trigger, min-idle floor, `pin`.
- Archiving a session whose transcript isn't flushed yet → **empty restore**. → resumable
  gate before any kill (attic's hard-won lesson).
- A registry that **drifts from reality** (the exact flaw of the manual shelf). → inventory
  is the single source, reconciled against live herdr/tmux.
- **Losing RC / flags on restore.** → restore runs `heal`.

## Constraints

- herdr **0.9.3 / protocol 22**. attic is pinned to 19 → reference only.
- **bash + python3**, following agent-sessions' structure (`bin/agent-sessions`,
  `lib/backend-{herdr,tmux}.sh`, `lib/agents.sh`, `lib/config.py`,
  `~/.config/agent-sessions/config.toml`).
- The **resumability gate is agent-specific** (Claude knows its transcript layout); the
  agent seam must let an agent refuse (codex refuses for now).
- **`heal` already exists** and is backend-aware; restore reuses it.
- india infra patterns: **systemd `--user` timers** (cf. `herdr-server`, disk-cleanup) and
  **tailnet via `tailscale serve`** (cf. codbash/drop/zavod). Commit email
  `23614956+superbereza@users.noreply.github.com`; the project's commit/PR trailers.
- Memory heritage: the herdr-migration skill already treats **< ~800 MB available** as a
  stop line; reuse a comparable threshold.

## Current state (confirmed on india, 2026-11-24)

- **~42 live claude/codex agents; 33 now registered** in `herdr-sessions.json` (was 1 at
  first review — the owner has since adopted the fleet). The RAM pain is now within the
  tracked set, which is why registered-only reap is viable.
- A registry entry carries `agent`, `cwd`, `params` (`permission_mode`/`model`/`effort`),
  `args`, `title`, `pane`, `workspace` — **but not the session uuid** (taken live from
  herdr at archive time).
- herdr auto-resumed panes run a **bare** argv (`claude --resume <uuid>`); the registry,
  not the live process, is the source of a session's flags.
- herdr gives **no activity timestamp** — only `agent_status`, `focused`, and monotonic
  seqs → idle must be self-tracked (above).
- `~/.local/share/agent-sessions/` does not exist yet; `~/dev/HERDR-SESSIONS.md` (the
  shelf this replaces) does.

## Approaches considered

**1. Adopt attic as the herdr mechanism (fork + bump the protocol pin), merge-view
registry.** Rejected: the pin rebreaks on every herdr upgrade; it's Python and Claude-only;
it means two inventories to merge; and it works against the "one engine-agnostic repo"
goal.

**2. Build archival into agent-sessions; attic as reference; single owned inventory.**
← **chosen.** Fits the existing backend×agent seam, one source of truth, multi-engine-ready,
and speaks protocol 22 natively (confirmed: a live attic dry-run enumerated and classified
our panes correctly — only its *reaping* is gated off by the pin).

**3. Reap policy: time-based (attic's "idle 4h") vs memory-pressure-based.**
← **pressure-based chosen.** The real goal is RAM relief, and the owner works across days;
pure time would archive needlessly and break the phone flow. Idle-time becomes the
*ordering* (who to shed first), free RAM the *trigger*, with a min-idle floor and `pin`.

**4. Restore-from-phone: concierge (message a live session) vs tailnet page with buttons.**
← **tailnet page (B) chosen**, matching the owner's dashboard-on-phone habit; the concierge
path (A) still works today as a zero-build fallback.

## The design

### Inventory (the parked-session store)
`~/.local/share/agent-sessions/archive/` — one **JSON manifest per archive**
(`id`, `agent`, `cwd`, `session_uuid`, `chat_title`, saved flags
[`permission_mode`/`model`/`effort`/`args`], `resume_argv`, `archived_at`, optional
scrollback-snapshot ref, `pinned`/`snoozed_until`, `restored_at[]`) plus an index for
fast listing. It is built at archive time from the session's `herdr-sessions.json` entry
(agent/cwd/flags/title) + the live `session_uuid` from herdr (`agent_session.value`, not
stored in the registry).

This **coexists** with the live registry, it does not subsume it: `herdr-sessions.json`
remains the record of *live* sessions (drives `heal` / `kill --all`); the inventory is the
record of *parked* ones. Archive moves an entry from live → inventory; restore moves it
back. The inventory replaces only the hand-kept `HERDR-SESSIONS.md` shelf. `ls --all`
merges live (herdr + registry) and parked (inventory) into one view — the single
reconciled picture the owner wanted.

### CLI surface (`bin/agent-sessions`)
`archive <session>` · `restore <id|title>` · `ls [--archived|--all]` ·
`show <id>` · `pin <session>` / `unpin` · `snooze <session> <until>` / `unsnooze` ·
`tick` · `reap [--dry-run]`. `ls` (live) reads herdr/tmux; `--archived` reads the
inventory; `--all` shows a merged, reconciled view.

### Backend seam (`lib/backend-*.sh`, contract += 3 ops)
- `backend_list_detailed` → per pane: focused?, agent status, session uuid, and
  **idle-time**. herdr exposes no wall-clock activity timestamp (only `agent_status` +
  monotonic seqs), so idle-time is **self-tracked**: each `tick` samples
  status/`state_change_seq` into a small state file and derives elapsed idle from **when
  agent-sessions first saw the session idle** — not from herdr. On a cold tracker nothing
  is reap-eligible until the floor elapses from first observation (safe cold start).
- `backend_archive <pane>` → **close the whole workspace/group** (not just the pane) to
  actually free RAM *and* stop herdr from auto-resuming the agent you just reaped.
- `backend_restore <manifest>` → create a fresh workspace in `cwd`, run the launch.
v1: herdr only; tmux stubs return "not implemented."

### Agent seam (`lib/agents.sh`)
- `agent_resumable <pane>` → claude: the gate is **agent is claude AND `session_uuid`
  present AND the transcript `~/.claude/projects/<cwd-encoded>/<uuid>.jsonl` exists and is
  non-empty** (attic's exact check — a fresh session has a uuid before its transcript is
  flushed, and resuming that yields an empty chat). Others refuse.
- `agent_resume_argv <uuid>` → claude: `claude --resume <uuid>` (+ saved flags at restore).
v1: claude only; codex refuses to be archived (honest, like attic).

### Reap policy
Candidate = **registered in `herdr-sessions.json`** AND agent pane AND not pinned/snoozed
AND not focused AND status ∉ {working, blocked} AND idle ≥ floor AND resumable.
**Trigger** = free RAM below a threshold. **Order** = longest-idle first. **Cap** ≤ N per
tick. Optional hard-age cap (default off). **Default mode = dry-run (soak)**: `tick` logs
verdicts and archives nothing until a config flag turns it live.

**Registered-only is deliberate** (resolves the "cover all vs only-ours" fork): a
registered session's flags are known (see below), so its restore is *faithful*; an
unregistered agent's original permission-mode/model are recorded nowhere, so reaping it
would risk the "lose flags on restore" anti-goal. As of 2026-11-24 the fleet is largely
adopted (33 of ~42 live agents registered), so registered-only still frees real RAM.
Unregistered agents are **shown** in `ls --all` (visibility) but **not auto-reaped**;
`ls` offers to adopt them so they become reap-eligible with faithful restore.

### tick driver
systemd `--user` timer `agent-sessions-archive.timer` → `agent-sessions tick`.

### Restore (full relaunch, not bare + heal)
`restore` rebuilds the launch from the manifest — `agent`, `cwd`, saved flags
(`permission_mode`, `model`, `effort`, `args`), chat `title` for the RC name — plus the
`session_uuid`, and relaunches **with those flags directly** (not a bare `--resume` left
for `heal` to patch). It then re-adds the session to `herdr-sessions.json`. This avoids
adding single-session targeting to `heal` (which stays as-is for the bulk herdr-restart
case) and guarantees RC/permission/model come back correct. Non-destructive: the archive
stays; the manifest gains a `restored_at` entry.

### Phone restore page (B)
A small tailnet-published page (via the `tailnet-publish` skill / `tailscale serve`, like
codbash/drop/zavod) listing parked sessions from the inventory, each with a **Restore**
button that hits a minimal local endpoint running `agent-sessions restore <id>`.

### Settings (`~/.config/agent-sessions/config.toml`, new `[archive]` section)
`enabled` (soak default), `free_ram_threshold`, `min_idle`, `max_per_tick`,
`hard_age_cap` (off), tick `interval`. `pin`/`snooze` state lives in the inventory, not
config.

## Left to the builder

- Starting values for `free_ram_threshold`, `min_idle`, `max_per_tick`, tick `interval`
  (sane defaults, tuned during soak).
- The scrollback-snapshot detail captured for `show`.
- The tailnet page's minimal server (reuse `tailnet-publish`; smallest endpoint that runs
  `restore`).
- Manifest schema specifics and index format.
- How `ls --all` merges/orders live + parked rows.
