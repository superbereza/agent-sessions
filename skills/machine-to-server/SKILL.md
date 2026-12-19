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

**Codex is in the same pass.** The move-list below collects **both** Claude and Codex sessions, and
`teleport <id> <server>` auto-detects the agent by which store holds the id (`~/.codex/sessions/**/rollout-*-<id>.jsonl`
= codex). Clone and migrate both work for Codex (codex `--migrate` to localhost is a no-op; a worktree
cwd is refused, as for Claude, unless you pass `--allow-worktree`); `--to auto|bb|herdr|tmux` lands it
(no Remote Control for Codex). Codex discovery differs — no pid→id state file — so it's a heuristic
(process scan + newest rollout per cwd); the deeper write-up is **sessions-to-bb** step 2b.

One chat only? Use **session-teleport**. This skill is the loop around it, plus the once-per-machine
prep (server readiness, config diff) you'd otherwise repeat.

## Pick the landing backend first — talk it through

Before you collect or move anything, **agree with the user which backend the whole batch lands on**
(it's the `--to` of every teleport). Don't silently default — say out loud what each gives, then
recommend. In order of what to reach for:

- **bb (recommended default)** — each chat becomes a thread in **bb's web UI** ([getbb.app](https://getbb.app)).
  Nothing to babysit on the server beyond the bb app; bb persists and resumes its own threads across
  reboot; it hosts **both Claude and Codex**. Pick this unless the user specifically wants the native
  phone Remote Control. `--to bb`.
- **herdr — if they want native Remote Control.** Claude sessions keep their **Remote Control chat on
  the phone**, and herdr (run as a service — see **tmux-to-herdr**, [herdr.dev](https://herdr.dev))
  keeps them alive across reboot with `heal`/`reconnect` and proper named RC chats. The right home for
  an RC-first workflow on a headless server. (Codex has no RC, but herdr still hosts it with
  `attach`/web UI.) `--to herdr`.
- **tmux — if they want neither of the above.** Barebones detached sessions you manage yourself.
  Claude still gets an RC chat, but nothing heals them or survives a reboot — it's the fallback when
  bb's UI and running a herdr service are both unwanted. `--to tmux`.

`--to auto` picks herdr if its server is running on the target, else tmux — fine for a quick move,
but for a deliberate migration **state the choice** so the user knows where their chats will live.
Decide the default for the batch here; you can still override `--to` per session in the loop.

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

Collect **Claude and Codex** here; both feed one move-list for the loop in section 5.

### 2a. Claude sessions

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

### 2b. Codex sessions

Codex has **no pid→id state file**, so discovery is a heuristic: scan processes for codex and pair
each one's cwd with the newest rollout for that cwd; list dormant rollouts by mtime. The id is the
36-char uuid at the end of the rollout file name.

```bash
python3 - <<'PY'
import os, glob, json, time, subprocess
home = os.path.expanduser("~")
roll = sorted(glob.glob(f"{home}/.codex/sessions/*/*/*/rollout-*-*.jsonl"), key=os.path.getmtime, reverse=True)
def meta_cwd(p):
    try:
        with open(p) as f:
            o = json.loads(f.readline())
        return (o.get("payload") or {}).get("cwd")
    except Exception: return None
# live: codex processes -> cwd -> newest rollout whose session_meta cwd matches
live_ids = set()
print("# LIVE codex (pair each process cwd with its newest rollout):")
try:
    pids = subprocess.check_output(["pgrep","-x","codex"], text=True).split()
except Exception:
    pids = []
for pid in pids:
    try: cwd = os.readlink(f"/proc/{pid}/cwd")          # macOS: lsof -a -p <pid> -d cwd -Fn
    except Exception: cwd = None
    hit = next((p for p in roll if cwd and meta_cwd(p) == cwd), None)
    if hit:
        rid = os.path.basename(hit)[:-6][-36:]
        live_ids.add(rid)
        print(f"  {rid}  {cwd}  (pid {pid})")
    else:
        print(f"  (pid {pid}) cwd {cwd} — no rollout matched; confirm with the user")
print("\n# DORMANT codex rollouts, newest first:")
for p in roll[:20]:
    rid = os.path.basename(p)[:-6][-36:]
    if rid in live_ids: continue
    print(f"  {time.strftime('%m-%d %H:%M', time.localtime(os.path.getmtime(p)))}  {rid}  <- {meta_cwd(p)}")
PY
```

Two live codex in one cwd are ambiguous — confirm which with the user. On macOS swap the
`/proc/<pid>/cwd` readlink for `lsof -a -p <pid> -d cwd -Fn` (take the `n`-prefixed line).

### Build the move-list

From **2a + 2b**: the **interactive** live Claude sessions and the live codex ones (+ any dormant
chats the user still wants). Note each one's **id** and **cwd** — teleport auto-detects the agent, so
Claude uuids and Codex ids go through the **same** loop in section 5 (no `--agent` needed); the cwd
decides how its project travels.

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

Loop your move-list, **one at a time** (Claude uuids and Codex ids both — teleport auto-detects the
agent, no `--agent` flag). Pick `--clone` (keep it running here too) vs `--migrate` (move it off this
machine):

```bash
UUID=<id>   # a Claude uuid or a Codex session id
CWD=<cwd>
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
