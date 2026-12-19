---
name: machine-to-server
description: 'Move ALL of a machine''s Claude Code (and Codex) chats to a server in one pass — collect every
  session with no registry (straight from what Claude Code writes), then teleport each to the
  target host and land it adopted on a backend there. Use when the user says "перевези все сессии
  на сервер", "переезжаем на сервер", "собери всё и закинь на сервер", "перенеси работу на
  удалённую машину", "move all my sessions to a server", "migrate this whole machine to a server",
  "bulk teleport everything to <host>". This is the bulk sibling of session-teleport (which moves
  ONE chat); it reuses the same registry-free discovery as sessions-to-bb. Includes general
  recommendations for preparing the target server. For moving a single chat, use session-teleport;
  day-to-day spawning/sending/closing is the agent-sessions skill.'
---

# machine-to-server — move a whole machine's chats to a server

Bulk version of **session-teleport**: discover every Claude Code session on this machine, then
`agent-sessions teleport <uuid> <server>` each one so it lands **adopted on a backend** on the
target (`--to auto|herdr|tmux|bb`). Discovery is registry-free — the same scan as **sessions-to-bb**,
built only on what Claude Code itself writes, so it works for any user on a stock install.

**Codex:** teleport accepts a Codex session id too (auto-detected via `~/.codex/sessions/**/rollout-*-<id>.jsonl`);
clone and migrate both work (codex `--migrate` to localhost is a no-op; a worktree cwd is refused, as for Claude, unless you pass --allow-worktree) and `--to auto|bb|herdr|tmux` lands it (no Remote Control for Codex).
Codex discovery is a process scan + newest rollout per cwd, see **sessions-to-bb** step 2b.

One chat only? Use **session-teleport**. This skill is the loop around it, plus the once-per-machine
prep (server readiness, config diff) you'd otherwise repeat.

## Iron rules

1. **One transcript — one process.** Default teleport mode is **`--clone`**: the source keeps
   running and the target gets a fresh uuid + its own Remote Control. Use **`--migrate`** (same
   uuid, source archived) only when you want the session to *leave* this machine — and then end the
   source session so one uuid is never driven in two places.
2. **The source `.jsonl` is never destroyed** — teleport copies, it doesn't delete. Rollback is
   just resuming the original uuid here.
3. **Target must be reachable, provisioned, and logged in** (section 1). Teleport lands via
   `agent-sessions spawn --resume` over ssh; a logged-out or unprovisioned target fails loudly.
4. **Projects don't ride along for free.** The chat moves; its files move by git or `teleport rsync`
   (section 4), per project, size-gated.
5. Only `interactive` sessions are worth moving; skip `sdk-cli` (harness-driven). One at a time,
   never teleport in parallel.
6. Finish with a report: moved (title, uuid, target backend), projects handled, skipped and why.

## 1. Prepare the target server (general recommendations)

This is **not** a hardening guide — follow your own server-setup practice. The target needs, at
minimum, for teleport to land a session:

- **SSH reachability** under a stable name/alias (`ssh <server>` works non-interactively). Prefer
  **key-based auth**; run sessions as a **non-root user**.
- On the target: **`claude`**, **`agent-sessions`**, and **`python3`** installed and on a known path
  (`~/.npm-global/bin`, `~/.local/bin`, `/usr/local/bin`, `~/bin` are probed). `teleport` aborts
  with `MISSING:<bin>` if any is absent.
- **`claude` logged in** on the target (teleport can't log in for you — a logged-out target lands a
  non-functional session). Verify: `ssh <server> 'claude --version'` and that it isn't stuck on a
  login prompt.
- **A backend to land on.** For a headless server, **herdr** (run as a service so sessions survive
  reboot — see the `tmux-to-herdr` skill and [herdr.dev](https://herdr.dev)) or plain **tmux**; **bb**
  ([getbb.app](https://getbb.app)) if you want threads in bb's UI. `--to auto` picks herdr if its
  server runs there, else tmux.
- **Reaching Remote Control / a UI privately** is your call: a private overlay network
  (e.g. WireGuard/Tailscale) is usually nicer than exposing anything publicly. Out of scope here.

Diff what else the target is missing (plugins, MCP servers, hooks, marketplaces) before you move:

```bash
agent-sessions teleport config-delta <server>     # read-only ~/.claude settings diff vs the target
```
Install/enable whatever it reports on the target, once, before the loop.

## 2. Collect every session — no registry needed

Claude Code writes a state file per **live** session at `~/.claude/sessions/<pid>.json`
(`{pid, sessionId, cwd, kind, …}`). Dormant chats are transcripts under `~/.claude/projects/`.
Scan both (same discovery as sessions-to-bb):

```bash
python3 - <<'PY'
import json, os, glob, time, errno
home = os.path.expanduser("~")
def alive(pid):
    try: os.kill(pid, 0)
    except OSError as e: return e.errno == errno.EPERM
    return True
live = set()
print("# LIVE sessions (move the interactive ones):")
for f in sorted(glob.glob(f"{home}/.claude/sessions/*.json")):
    try: d = json.load(open(f))
    except Exception: continue
    pid, sid = d.get("pid"), d.get("sessionId")
    if not pid or not sid or not alive(pid): continue        # stale file = session ended
    live.add(sid)
    print(f"  {d.get('kind','?'):11} {sid}  {d.get('cwd','?')}  (pid {pid})")
print("\n# DORMANT transcripts, newest first:")
for p in sorted(glob.glob(f"{home}/.claude/projects/*/*.jsonl"), key=os.path.getmtime, reverse=True)[:20]:
    u = os.path.basename(p)[:-6]
    if u in live: continue
    print(f"  {time.strftime('%m-%d %H:%M', time.localtime(os.path.getmtime(p)))}  {u}  <- {os.path.basename(os.path.dirname(p))}")
PY
```

Build your move-list from the **interactive** live ones (+ any dormant chats the user still wants).
Note each one's **uuid** and **cwd** — you'll need the cwd to decide how its project travels.

## 3. Worktree-bound sessions first

A session whose cwd is inside a git worktree can't be relocated by copying its transcript (resume
replays `EnterWorktree`). For each such session, drive it out **before** teleporting:

```bash
agent-sessions teleport exit-worktree <uuid>       # moves the live session back to the repo root
```
(or pass `--allow-worktree` to teleport if you truly mean to.)

## 4. Decide how each project travels

Per distinct `cwd` in your move-list, check once what its files need:

```bash
agent-sessions teleport preflight <cwd> [<cwd> …]   # git state + important gitignored files → clone vs rsync
```
- **clean & pushed** → on the target, `git clone`/`pull` is enough (teleport's `--target-cwd` points
  the landed chat at it).
- **local/gitignored state that matters** → bring it with `agent-sessions teleport rsync <cwd>
  <server>:<path>` (size-gated: over ~200 MB it shows a per-dir breakdown and needs `--yes`).

## 5. Teleport each session

Loop your move-list, **one at a time**. Pick `--clone` (keep it running here too) vs `--migrate`
(move it off this machine):

```bash
UUID=<uuid>; CWD=<cwd>
agent-sessions teleport "$UUID" <server> \
    --to auto \                     # or herdr|tmux|bb
    --clone \                       # or --migrate (then end the source session here)
    --target-cwd <abs path on server> \   # where the project lives on the target
    --name "<server>/<project>"     # optional; teleport defaults to a <host>/<dir> name
# --migrate: after it lands, end the source session so one uuid isn't driven twice (rule 1).
```

Teleport ships the (rewritten, for clone) transcript + the session's memory, lands it via
`agent-sessions spawn --resume` on the target, and prints what spawn returns (RC status/URL for
herdr/tmux, the bb thread for bb). Repeat for the next session.

## 6. Verify & report

- **Verify:** `ssh <server> 'agent-sessions ls'` shows the landed sessions; open one and ask
  something that needs context to confirm history came across.
- **Rollback (rule 2):** the source transcripts are untouched — resume any uuid here with
  `agent-sessions spawn <cwd> <title> --resume <uuid>` (or `claude --resume <uuid>`).
- **Report:** moved (`title | uuid | target backend`), projects handled (clone vs rsync), anything
  skipped (`sdk-cli`, not wanted, or failed — with the reason), and whether clones left the source
  sessions still running here.

## Network gotcha

If ssh to the server closes with `Connection closed by 198.18.x.x` and a *changing* IP, that's
source-side DNS interception by a fake-IP VPN/proxy — the server is fine; use a literal IP or a
stable alias. (Same note lives in session-teleport.)

## Cheat sheet

```bash
agent-sessions teleport config-delta <server>            # once: what the target is missing
agent-sessions teleport preflight <cwd> …                # per project: clone vs rsync
agent-sessions teleport rsync <cwd> <server>:<path> [--yes]   # bring gitignored/local state
agent-sessions teleport exit-worktree <uuid>             # worktree sessions, before moving
agent-sessions teleport <uuid> <server> [--to …] [--clone|--migrate] [--target-cwd P] [--name T]
ssh <server> 'agent-sessions ls'                         # verify on the target
```
Single chat, full flag set, and the clone/migrate details: the **session-teleport** skill.
