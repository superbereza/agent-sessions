---
name: sessions-to-bb
description: 'Migrate / adopt plain Claude Code OR Codex sessions into bb (getbb.app) threads without losing a
  single conversation — collect every running Claude Code and Codex session on this machine with NO
  registry (straight from what the agents themselves write), then adopt each into a bb thread. Use when the
  user says "перенеси сессии в bb", "мигрируй с обычного Claude Code на bb", "перенеси codex сессии в bb",
  "переезжаем на bb", "собери все мои сессии и залей в bb", "move my Claude Code sessions to bb",
  "move my Codex sessions to bb", "migrate from plain Claude Code or Codex to bb", "move all my chats
  into bb", or asks how to switch a machine from bare Claude Code / Codex to bb. Covers installing bb
  from zero, discovering live + dormant sessions without any helper tool, migrating one or all of them,
  verifying and rolling back. Day-to-day spawning/sending/closing afterwards is the agent-sessions
  skill; tmux→herdr is tmux-to-herdr.'
---

# sessions-to-bb — plain Claude Code or Codex → bb, nothing lost

**bb** ([getbb.app](https://getbb.app)) is an agentic IDE: a background server (`bb-app`) that
hosts coding-agent conversations as **threads** in its own web UI, grouped into **projects**. A bb
thread is **not** a terminal pane bb runs inside — bb owns the process and **persists/resumes it
itself**. Moving a Claude Code chat into bb = **adopting** its transcript: bb opens a thread and
repoints that thread's identity to your existing Claude session **uuid**, so the whole history and
context come across and the chat keeps going inside bb.

This works for **any** Claude Code or Codex user — it needs nothing but a stock install and bb. (Codex specifics: step 2b; the rest is written for Claude, and the Codex differences are called out.)
No herdr, no tmux, no claude-keep, no agent-sessions registry is required to *find* your sessions:
Claude Code already writes everything needed (below).

| before | after |
|---|---|
| `claude` in a terminal / tmux / herdr pane | a **bb thread** in bb's UI, driven by `agent-sessions … --backend bb` |
| scrollback lives only in your terminal | thread history in bb; transcript still on disk at `~/.claude/projects/…/<uuid>.jsonl` |
| "which sessions do I have running?" by eye | one scan of `~/.claude/sessions/*.json` (step 2) |

## Iron rules

1. **One transcript — one process.** Never run `claude --resume <uuid>` in a terminal **and** in
   bb at the same time. End the terminal/pane session first (`/exit`), then adopt it into bb.
2. **bb never touches the source `.jsonl`.** Adoption only reads the transcript and edits bb's own
   database. So rollback is always "resume the uuid back in a terminal" — nothing is destroyed.
3. **Memory:** every adopted session becomes a live `claude` **hosted under `bb-app`** (its cgroup).
   Bulk-adopting many sessions spins up many hosted claudes — watch the `bb-app` memory cap
   (step 1) and `free -h` before each (step 4).
4. **Only `interactive` sessions migrate.** A session whose state file says `kind: sdk-cli` is
   already driven by a harness (bb itself, or another SDK) — skip it. Terminal/tmux/herdr claudes
   are all `interactive`.
5. Only this machine. Other machines have their own bb server and their own sessions.
6. Finish with a report: migrated (title, uuid, thread), skipped and why.

## 1. Install bb and run the server (skip if bb is already up)

`bb status` printing a project/thread (not an error) means the server is already running — jump to
step 2. Otherwise:

```bash
npm install -g bb-app          # getbb.app — installs both the `bb-app` server and the `bb` CLI
```

**Linux (systemd user unit, starts at boot without login):**
```bash
mkdir -p ~/.config/systemd/user
cat > ~/.config/systemd/user/bb-app.service <<'EOF'
[Unit]
Description=bb (getbb.app) agentic IDE
After=network-online.target

[Service]
Type=simple
ExecStart=%h/.npm-global/bin/bb-app
Restart=on-failure
RestartSec=5
# Memory guard: this soft cap bounds the WHOLE bb cgroup — bb's own workers PLUS every
# claude session bb hosts (they run as bb-app children, in this cgroup). Size it for
# bb + its sessions, not bb alone: too low and MemoryHigh force-reclaims the subtree into
# swap on a box with free RAM → swap thrash, stalled sessions. Start at 8G, raise if needed.
MemoryHigh=8G
OOMScoreAdjust=200

[Install]
WantedBy=default.target
EOF
systemctl --user daemon-reload && systemctl --user enable --now bb-app
sudo loginctl enable-linger "$USER"    # ask the user first — survive logout/reboot
```
(Adjust `ExecStart` if your npm global bin is elsewhere: `dirname "$(command -v bb-app)"`. To
expose the UI on a tailnet/host instead of locally, add `Environment=BB_APP_URL=https://<host>:3443`.)

**macOS:** open the bb app (it starts the server), or a launchd agent running `bb-app`.

**Verify:** `bb status` prints a project + data dir (`~/.bb`). agent-sessions reaches it:
`agent-sessions ls` shows a `## bb` section without a "bb server not reachable" error.

## 2. Collect every session — no registry needed

Claude Code writes a state file per **live** session at `~/.claude/sessions/<pid>.json`
(`{pid, sessionId, cwd, kind, entrypoint, …}`) — this is the authoritative, install-agnostic map
of what is running right now, whether it was started bare, in tmux, or in herdr. Dormant chats are
just transcripts under `~/.claude/projects/`. Scan both:

```bash
python3 - <<'PY'
import json, os, glob, time, errno
home = os.path.expanduser("~")
def alive(pid):
    try: os.kill(pid, 0)
    except OSError as e: return e.errno == errno.EPERM
    return True
live_uuids = set()
print("# LIVE Claude Code sessions (migrate the interactive ones):")
for f in sorted(glob.glob(f"{home}/.claude/sessions/*.json")):
    try: d = json.load(open(f))
    except Exception: continue
    pid, sid = d.get("pid"), d.get("sessionId")
    if not pid or not sid or not alive(pid): continue      # stale file = session already ended
    live_uuids.add(sid)
    print(f"  {d.get('kind','?'):11} {sid}  {d.get('cwd','?')}  (pid {pid}, {d.get('entrypoint','?')})")
print("\n# DORMANT transcripts, newest first (resume candidates):")
tx = glob.glob(f"{home}/.claude/projects/*/*.jsonl")
for p in sorted(tx, key=os.path.getmtime, reverse=True)[:20]:
    uuid = os.path.basename(p)[:-6]
    if uuid in live_uuids: continue
    enc = os.path.basename(os.path.dirname(p))
    print(f"  {time.strftime('%m-%d %H:%M', time.localtime(os.path.getmtime(p)))}  {uuid}  <- {enc}")
PY
```

- **Live & `interactive`** → migrate (step 3/4). The `cwd` is the real project dir to pass to
  `spawn`. **Skip `sdk-cli`** (already harness-driven — rule 4).
- **Dormant** → migrate on demand; the encoded dir name is lossy, so use the `cwd` from a live
  file, or your own knowledge of where that project lives, as the `spawn` path.
- A session already visible in `agent-sessions ls` under herdr/tmux can be read there too — but the
  scan above is what works on a machine with **no** agent-sessions-managed sessions at all.

## 2b. Codex sessions — discovery differs (no pid→id file)

Claude writes a per-pid state file (`~/.claude/sessions/<pid>.json`); **Codex has no such file**,
so there is no direct pid→session-id map. Codex discovery is therefore a heuristic:

- **Live:** scan processes for `codex` (`pgrep -a codex`, take each pid's cwd from
  `/proc/<pid>/cwd` on Linux, or `lsof -a -p <pid> -d cwd -Fn` on macOS), then pair each cwd with the **newest**
  `~/.codex/sessions/**/rollout-*-<id>.jsonl` whose `session_meta` cwd matches. Two live codex in
  one cwd are ambiguous — confirm with the user.
- **Dormant:** rollouts under `~/.codex/sessions/<Y>/<M>/<D>/rollout-<ts>-<id>.jsonl`, newest
  mtime first; the `<id>` is the 36-char uuid at the end of the file name.

Adopt (one transcript = one process). `move` stops a managed live session for you; only the bare
`spawn … --resume` path needs you to end the live codex yourself first:

```bash
agent-sessions move "$TITLE" --to bb        # managed live session — auto-discovers the codex id
agent-sessions spawn "$CWD" "$TITLE" --backend bb --agent codex --resume "$ID"   # dormant / bare
```

Codex has no Remote Control chat, so step 5 does not apply to it.

## 3. Migrate one session

The landing verb is the same in every case — `agent-sessions spawn <cwd> <title> --backend bb
--agent claude --resume <uuid>` — bb finds/creates the project for `<cwd>` (by git remote) and
repoints a fresh thread onto `<uuid>`. Pick the path by how the source is running:

```bash
CWD=<cwd from step 2>; UUID=<uuid>; TITLE=<a name you'll recognize>

# (a) LIVE in a terminal / tmux / herdr pane — end it first (rule 1), then adopt:
#     in that pane:  /exit        (tmux: tmux send-keys -t <name> '/exit' Enter; herdr: herdr agent send-keys <name> … )
agent-sessions spawn "$CWD" "$TITLE" --backend bb --agent claude --resume "$UUID"

# (b) LIVE and already managed by agent-sessions (herdr/tmux) — one move, it stops the source for you:
agent-sessions move "$TITLE" --to bb        # see step 5 for the Remote-Control choice

# (c) DORMANT (no live process) — adopt straight away:
agent-sessions spawn "$CWD" "$TITLE" --backend bb --agent claude --resume "$UUID"
```

- **Repo with no git remote** (or to force a project): add `--project <id|name>` — otherwise bb
  groups the thread by the cwd's git remote (all worktrees of one repo share a project).
- The spawn prints `SESSION: … (bb thread thr_…)  adopted <uuid>`. Open it in the bb UI
  (`agent-sessions refresh "$TITLE"` prints the thread URL).

## 4. Migrate in bulk

Walk the **live interactive** list from step 2, one at a time (never adopt in parallel). For each:
check memory, end the source, adopt, confirm.

```bash
free -h                                  # before each — rule 3; under ~800 MB free, stop and ask
# end the source session in its terminal/pane (rule 1), then:
agent-sessions spawn "$CWD" "$TITLE" --backend bb --agent claude --resume "$UUID"
agent-sessions ls | grep "$UUID" || echo "check: $TITLE not showing under bb yet"
```

Then sweep the dormant chats the user still wants the same way (path (c)). Keep a running tally for
the report.

## 5. Remote Control, when moving a herdr/tmux claude (path 3b)

A live herdr/tmux Claude session has a Remote Control chat on the user's device. `agent-sessions
move … --to bb` **cleanly disconnects** it by default (it disappears from claude.ai), since the
conversation now lives in bb. Pass **`--keep-rc`** to leave the old RC chat as a ghost instead.
**Ask the owner which they want** when it isn't obvious. (Adopting a *bare* terminal session via
`spawn` has no RC chat to worry about.)

## 6. Verify & roll back

**Verify:** the thread shows in `agent-sessions ls` under `## bb` and opens in the bb UI with the
full prior conversation in context (bb doesn't replay old scrollback into its UI, but the agent has
the history — ask it something that needs context to confirm). Survives a server restart:
`systemctl --user restart bb-app` (ask first — restarts bb's hosted sessions), then `bb status`.

**Rollback (rule 2 makes this safe):** the source `.jsonl` is untouched. To go back, stop the bb
thread (`agent-sessions kill "$TITLE"`) and resume the uuid where it came from —
`claude --resume <uuid>` in a terminal, or `agent-sessions spawn <cwd> <title> --resume <uuid>`
for herdr/tmux. One transcript, one process (rule 1): don't run both at once.

## 7. Report

- Migrated: `title | uuid | bb thread | project`.
- Skipped: `sdk-cli` sessions (already harness-driven), anything the user didn't want, anything
  that failed (with the reason).
- Note the bb UI URL and whether any RC chats were disconnected or kept.

## Cheat sheet (raw bb)

```bash
bb status                                 # server alive? current project/thread/data-dir
bb project list --json                    # projects (threads group here, by git remote)
bb thread list --json                     # every thread
bb thread tell <thr_…> "<text>"           # message a thread
bb thread unarchive|stop <thr_…>          # bring back / release a thread's runtime
bb guide                                  # bb's own overview + CLI guide
```
Data dir: `~/.bb`. agent-sessions' bb backend drives all of this for you; reach for raw `bb` only
to inspect or recover.
