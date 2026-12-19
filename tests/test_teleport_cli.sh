#!/usr/bin/env bash
# CLI tests for `agent-sessions teleport … localhost`. Runs under a temp HOME.
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$REPO/bin/agent-sessions"
FAILS=0
ok()   { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAILS=$((FAILS+1)); }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else fail "$name"; fi; }

export HOME; HOME=$(mktemp -d); trap 'rm -rf "$HOME"' EXIT
mkdir -p "$HOME/.config"
P="$HOME/.claude/projects"
OLD=11111111-2222-3333-4444-555555555555

seed() { # seed <enc> <uuid> <cwd>
    mkdir -p "$P/$1"
    {
        printf '{"type":"bridge-session","sessionId":"%s","bridgeSessionId":"br_1"}\n' "$2"
        printf '{"type":"user","sessionId":"%s","cwd":"%s","message":{"content":"hi"}}\n' "$2" "$3"
    } > "$P/$1/$2.jsonl"
}

# 1. clone relocate
seed -tmp-src "$OLD" /tmp/src
mkdir -p "$P/-tmp-src/memory"; echo new > "$P/-tmp-src/memory/new.md"
out=$("$CLI" teleport "$OLD" localhost --target-cwd /tmp/dst --clone 2>&1); rc=$?
files=$(ls "$P/-tmp-dst"/*.jsonl 2>/dev/null)
check "clone: exit 0" test $rc -eq 0
check "clone: exactly one new file" test "$(ls "$P/-tmp-dst" 2>/dev/null | grep -c jsonl)" -eq 1
check "clone: new uuid name" test -n "$files" -a "$(basename "$files")" != "$OLD.jsonl"
check "clone: bridge stripped" bash -c '! grep -q "bridge" "$1"' _ "$files"
check "clone: old uuid absent" bash -c '! grep -q "$2" "$1"' _ "$files" "$OLD"
check "clone: memory copied when target has none" test -f "$P/-tmp-dst/memory/new.md"

# 2. migrate
out=$("$CLI" teleport "$OLD" localhost --target-cwd /tmp/dst2 --migrate 2>&1)
check "migrate: same uuid file" test -f "$P/-tmp-dst2/$OLD.jsonl"
check "migrate: byte-identical" cmp -s "$P/-tmp-src/$OLD.jsonl" "$P/-tmp-dst2/$OLD.jsonl"

# 3. worktree guard
WU=aaaaaaaa-2222-3333-4444-555555555555
seed -x--claude-worktrees-w "$WU" /x/.claude/worktrees/w
err=$("$CLI" teleport "$WU" localhost --target-cwd /tmp/wt --migrate 2>&1); rc=$?
check "worktree: refused" test $rc -ne 0
check "worktree: mentions exit-worktree" bash -c 'grep -q exit-worktree <<<"$1"' _ "$err"
check "worktree: nothing copied" test ! -e "$P/-tmp-wt/$WU.jsonl"
"$CLI" teleport "$WU" localhost --target-cwd /tmp/wt --migrate --allow-worktree >/dev/null 2>&1; rc=$?
check "worktree: --allow-worktree proceeds" test $rc -eq 0 -a -f "$P/-tmp-wt/$WU.jsonl"

# 4. memory not clobbered
mkdir -p "$P/-tmp-keep/memory"; echo keep > "$P/-tmp-keep/memory/keep.md"
echo SRC > "$P/-tmp-src/memory/keep.md"
"$CLI" teleport "$OLD" localhost --target-cwd /tmp/keep --clone >/dev/null 2>&1
check "memory: keep.md untouched" test "$(cat "$P/-tmp-keep/memory/keep.md")" = keep
check "memory: new.md not injected" test ! -e "$P/-tmp-keep/memory/new.md"

# 5. dry-run
out=$("$CLI" teleport "$OLD" localhost --target-cwd /tmp/dry --clone --dry-run 2>&1); rc=$?
check "dry-run: exit 0" test $rc -eq 0
check "dry-run: prints plan" bash -c 'grep -qi "plan" <<<"$1"' _ "$out"
check "dry-run: copies nothing" test ! -e "$P/-tmp-dry"

# 6. existing target transcript: refuse, dry-run reports, --force overwrites
"$CLI" teleport "$OLD" localhost --target-cwd /tmp/dst2 --migrate >/dev/null 2>&1; rc=$?
check "exists: migrate onto existing refused" test $rc -ne 0
echo MARK >> "$P/-tmp-dst2/$OLD.jsonl"
"$CLI" teleport "$OLD" localhost --target-cwd /tmp/dst2 --migrate >/dev/null 2>&1
check "exists: refused leaves target intact" grep -q MARK "$P/-tmp-dst2/$OLD.jsonl"
out=$("$CLI" teleport "$OLD" localhost --target-cwd /tmp/dst2 --migrate --dry-run 2>&1)
check "exists: dry-run says would refuse" bash -c 'grep -q "would refuse" <<<"$1"' _ "$out"
"$CLI" teleport "$OLD" localhost --target-cwd /tmp/dst2 --migrate --force >/dev/null 2>&1; rc=$?
check "exists: --force overwrites" test $rc -eq 0 && ! grep -q MARK "$P/-tmp-dst2/$OLD.jsonl"

# 7. relative target-cwd rejected
err=$("$CLI" teleport "$OLD" localhost --target-cwd rel/dir --clone 2>&1); rc=$?
check "relative target-cwd rejected" test $rc -ne 0
check "relative target-cwd mentions absolute" bash -c 'grep -q absolute <<<"$1"' _ "$err"

# 8. remote dry-run
out=$("$CLI" teleport "$OLD" localhost-fake --target-cwd /srv/proj --clone --dry-run 2>&1); rc=$?
check "remote dry-run: exit 0" test $rc -eq 0
check "remote: rsync line" bash -c 'grep -Eq "rsync -aP .* localhost-fake:~/.claude/projects/-srv-proj/[0-9a-f-]{36}\.jsonl" <<<"$1"' _ "$out"
check "remote: spawn line + machine-prefixed name" bash -c 'grep -Eq "agent-sessions spawn /srv/proj localhost-fake/proj --backend auto --agent claude --resume [0-9a-f-]{36}" <<<"$1"' _ "$out"
check "remote: clone uuid differs on spawn line" bash -c '! grep -q "resume $2" <<<"$1"' _ "$out" "$OLD"
check "remote: probe described" bash -c 'grep -q "agent-sessions, claude" <<<"$1"' _ "$out"
check "remote: ssh mkdir line" bash -c 'grep -q "mkdir -p ~/.claude/projects/-srv-proj" <<<"$1"' _ "$out"
out=$("$CLI" teleport "$OLD" localhost-fake --target-cwd /srv/proj --migrate --dry-run 2>&1)
check "remote migrate: same uuid on spawn line" bash -c 'grep -q "resume $2" <<<"$1"' _ "$out" "$OLD"
out=$("$CLI" teleport "$OLD" h --target-cwd /srv/p --migrate --name "my chat" --to tmux --dry-run 2>&1)
check "remote: --name/--to honoured" bash -c 'grep -q "my. chat --backend tmux" <<<"$1"' _ "$out"

# 9. symlink resolve + self effort carry
out=$("$CLI" teleport "$OLD" h --target-cwd /srv/link --migrate --dry-run 2>&1)
check "remote: resolve step on target" bash -c 'grep -q "resolve: .*ssh h .cd /srv/link && pwd -P" <<<"$1"' _ "$out"
out=$(CLAUDE_CODE_SESSION_ID=$OLD CLAUDE_EFFORT=high "$CLI" teleport "$OLD" h --target-cwd /srv/p --migrate --dry-run 2>&1)
check "self: CLAUDE_EFFORT carried" bash -c 'grep -q -- "--effort high" <<<"$1"' _ "$out"
out=$(CLAUDE_CODE_SESSION_ID=other CLAUDE_EFFORT=high "$CLI" teleport "$OLD" h --target-cwd /srv/p --migrate --dry-run 2>&1)
check "non-self: effort omitted" bash -c '! grep -q -- "--effort" <<<"$1"' _ "$out"
out=$(CLAUDE_CODE_SESSION_ID=$OLD CLAUDE_EFFORT=high "$CLI" teleport "$OLD" h --target-cwd /srv/p --effort low --migrate --dry-run 2>&1)
check "self: explicit --effort wins" bash -c 'grep -q -- "--effort low" <<<"$1"' _ "$out"

# 10. exit-worktree
out=$("$CLI" teleport exit-worktree "$OLD" 2>&1); rc=$?
check "exit-worktree: dispatched (not a session query)" bash -c '! grep -Eq "unknown|usage: .* teleport <session" <<<"$1"' _ "$out"
check "exit-worktree: no live session -> non-zero" test $rc -ne 0
check "exit-worktree: clear no-live message" bash -c 'grep -q "no live session for $2" <<<"$1"' _ "$out" "$OLD"
out=$("$CLI" teleport exit-worktree 2>&1); rc=$?
check "exit-worktree: needs arg" test $rc -ne 0
LIVEU=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
mkdir -p /tmp/tpx-repo/.claude/worktrees/wt1
( cd /tmp/tpx-repo/.claude/worktrees/wt1 && exec -a "claude --resume $LIVEU" sleep 30 ) & FAKEPID=$!
sleep 0.5
out=$("$CLI" teleport exit-worktree "$LIVEU" --dry-run 2>&1); rc=$?
check "exit-worktree: dry-run exit 0 on live worktree session" test $rc -eq 0
check "exit-worktree: drives via agent-sessions send" bash -c 'grep -q "agent-sessions send --raw $2" <<<"$1"' _ "$out" "$LIVEU"
check "exit-worktree: no tmux send-keys" bash -c '! grep -q "send-keys" <<<"$1"' _ "$out"
kill $FAKEPID 2>/dev/null; wait $FAKEPID 2>/dev/null
mkdir -p /tmp/tpx-plain
( cd /tmp/tpx-plain && exec -a "claude --resume $LIVEU" sleep 30 ) & FAKEPID=$!
sleep 0.5
out=$("$CLI" teleport exit-worktree "$LIVEU" 2>&1); rc=$?
check "exit-worktree: not in worktree -> exit 0" test $rc -eq 0
check "exit-worktree: not-in-worktree message" bash -c 'grep -q "not in a worktree" <<<"$1"' _ "$out"
kill $FAKEPID 2>/dev/null; wait $FAKEPID 2>/dev/null
rm -rf /tmp/tpx-repo /tmp/tpx-plain

# 5. source-side helpers: preflight / rsync / config-delta
GR=$(mktemp -d)
git init -q "$GR/clean" && ( cd "$GR/clean" && git config user.email a@b && git config user.name t && echo x > f && git add f && git commit -qm i )
out=$("$CLI" teleport preflight "$GR/clean" 2>&1)
check "preflight: clean repo w/o upstream -> not clone-clean (note)" bash -c 'grep -q "recommend: " <<<"$1"' _ "$out"
git clone -q "$GR/clean" "$GR/pushed" && ( cd "$GR/pushed" && git config user.email a@b && git config user.name t )
out=$("$CLI" teleport preflight "$GR/pushed" 2>&1)
check "preflight: clean+pushed -> recommend: clone" bash -c 'grep -q "recommend: clone" <<<"$1"' _ "$out"
echo dirty >> "$GR/pushed/f"
out=$("$CLI" teleport preflight "$GR/pushed" 2>&1)
check "preflight: dirty -> recommend: rsync" bash -c 'grep -q "recommend: rsync" <<<"$1"' _ "$out"
mkdir -p "$GR/big/sub1" "$GR/big/sub2"; head -c 3000000 /dev/zero > "$GR/big/sub1/blob"; echo s > "$GR/big/sub2/f"
out=$(RSYNC_CONFIRM_THRESHOLD_MB=1 "$CLI" teleport rsync "$GR/big" "$GR/dst" 2>&1); rc=$?
check "rsync: over threshold w/o --yes -> non-zero" test $rc -ne 0
check "rsync: per-dir breakdown printed" bash -c 'grep -q "sub1" <<<"$1"' _ "$out"
check "rsync: nothing copied" test ! -e "$GR/dst"
mkdir -p "$GR/big/.git" "$GR/big/node_modules"; echo e > "$GR/big/.env"; echo n > "$GR/big/node_modules/x"; echo g > "$GR/big/.git/HEAD"
out=$(RSYNC_CONFIRM_THRESHOLD_MB=1 "$CLI" teleport rsync "$GR/big" "$GR/dst" --yes 2>&1); rc=$?
check "rsync: --yes copies" test $rc -eq 0 -a -f "$GR/dst/sub2/f"
check "rsync: keeps .env and .git" test -f "$GR/dst/.env" -a -f "$GR/dst/.git/HEAD"
check "rsync: excludes node_modules" test ! -e "$GR/dst/node_modules"
out=$("$CLI" teleport config-delta nonexistent-host.invalid 2>&1); rc=$?
check "config-delta: dispatched, fails cleanly on unreachable host" bash -c '[[ $1 -ne 0 ]] && grep -q "couldn.t read target config" <<<"$2"' _ $rc "$out"
rm -rf "$GR"

# 10. help text no longer says localhost-only
check "help: not localhost-only" bash -c '! "$1" help 2>&1 | grep -q "localhost only"' _ "$CLI"

# 11. agent auto-detection (claude vs codex vs neither)
CX=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
NONE=99999999-8888-7777-6666-555555555555
mkdir -p "$HOME/.codex/sessions/2026/12/19"
CXF="$HOME/.codex/sessions/2026/12/19/rollout-2026-12-19T10-00-00-$CX.jsonl"
printf '{"type":"session_meta","payload":{"id":"%s","cwd":"/tmp/cxsrc"}}\n' "$CX" > "$CXF"
out=$("$CLI" teleport "$CX" localhost --target-cwd /tmp/cxdst --dry-run 2>&1); rc=$?
check "detect: codex-only dry-run exit 0" test $rc -eq 0
check "detect: codex agent named" bash -c 'grep -Eq "agent: +codex" <<<"$1"' _ "$out"
# pin: the codex cwd-picker string is wired into the blocked-dialog regex, so
# autoresolve_tick actually gets to fire on it (lib/autoresolve.sh rule would
# otherwise be inert — see lib/agents.sh agent_codex_blocked_re).
check "autoresolve: codex blocked_re matches the cwd picker" bash -c '
    . "$1/lib/agents.sh"
    re=$(agent_codex_blocked_re)
    [[ "Session = latest cwd recorded in the previous run." =~ $re ]]
' _ "$REPO"
check "detect: codex rollout is source" bash -c 'grep -qF "source:      $2" <<<"$1"' _ "$out" "$CXF"
check "detect: codex cwd detected" bash -c 'grep -q "cwd /tmp/cxsrc" <<<"$1"' _ "$out"
out=$("$CLI" teleport "$OLD" localhost --target-cwd /tmp/cldst --dry-run 2>&1); rc=$?
check "detect: claude-only resolves claude" bash -c '! grep -q "agent: " <<<"$1" && grep -q "/.claude/projects/" <<<"$1"' _ "$out"
out=$("$CLI" teleport "$NONE" localhost --dry-run 2>&1); rc=$?
check "detect: neither -> error" test $rc -ne 0
check "detect: error names both stores" bash -c 'grep -q "~/.claude" <<<"$1" && grep -q "~/.codex" <<<"$1"' _ "$out"

# 11b. fix round: newest wins, non-dry guard, both/neither stores
mkdir -p "$HOME/.codex/sessions/2026/12/20"
CXF2="$HOME/.codex/sessions/2026/12/20/rollout-2026-12-20T10-00-00-$CX.jsonl"
printf '{"type":"session_meta","payload":{"id":"%s","cwd":"/tmp/cxnew"}}\n' "$CX" > "$CXF2"
touch -t 202612010000 "$CXF"; touch -t 202612100000 "$CXF2"
out=$("$CLI" teleport "$CX" localhost --dry-run 2>&1)
check "detect: newest rollout wins" bash -c 'grep -qF "source:      $2" <<<"$1"' _ "$out" "$CXF2"
touch -t 202612150000 "$CXF"; touch -t 202612100000 "$CXF2"
out=$("$CLI" teleport "$CX" localhost --dry-run 2>&1)
check "detect: newest wins after mtime flip" bash -c 'grep -qF "source:      $2" <<<"$1"' _ "$out" "$CXF"
# remote codex is wired (no die guard); exercised with local ssh/rsync shims below (section 13)
out=$("$CLI" teleport "$CX" localhost --dry-run 2>&1)
check "codex dry-run: no guard message" bash -c '! grep -q "not wired yet" <<<"$1"' _ "$out"
# both stores hold the id -> claude, deterministically
BOTH=bbbbbbbb-1111-2222-3333-444444444444
seed -tmp-both "$BOTH" /tmp/both
printf '{"type":"session_meta","payload":{"cwd":"/tmp/bothcx"}}\n' > "$HOME/.codex/sessions/2026/12/19/rollout-2026-12-19T11-00-00-$BOTH.jsonl"
out=$("$CLI" teleport "$BOTH" localhost --target-cwd /tmp/bothdst --dry-run 2>&1); rc=$?
check "detect: both stores rc 0" test $rc -eq 0
check "detect: both stores -> claude" bash -c '! grep -q "agent: " <<<"$1" && grep -q "$2/-tmp-both/$3.jsonl" <<<"$1"' _ "$out" "$P" "$BOTH"
# neither store, no ~/.claude/projects at all
H2=$(mktemp -d)
out=$(HOME=$H2 "$CLI" teleport "$NONE" localhost --dry-run 2>&1); rc=$?
check "detect: neither+no projects rc 1" test $rc -eq 1
check "detect: neither+no projects both stores" bash -c 'grep -q "~/.claude" <<<"$1" && grep -q "~/.codex" <<<"$1"' _ "$out"
rm -rf "$H2"

# 12. codex localhost relocate
C2=cccccccc-1111-2222-3333-444444444444
mkdir -p "$HOME/.codex/sessions/2026/11/01" "$HOME/cxdst"
C2F="$HOME/.codex/sessions/2026/11/01/rollout-2026-11-01T10-00-00-$C2.jsonl"
printf '{"type":"session_meta","payload":{"id":"%s","cwd":"/tmp/c2src"}}\n{"type":"event","payload":{"turn_id":"cccccccc-1111-2222-3333-999999999999"}}\n' "$C2" > "$C2F"
touch -t 202612010000 "$C2F"
out=$("$CLI" teleport "$C2" localhost --target-cwd "$HOME/cxdst" --clone --dry-run 2>&1); rc=$?
check "cx local dry: rc 0" test $rc -eq 0
check "cx local dry: codex target path" bash -c 'grep -Eq "transcript: +$2/.codex/sessions/[0-9]{4}/[0-9]{2}/[0-9]{2}/rollout-[0-9T-]+-[0-9a-f-]{36}\.jsonl" <<<"$1"' _ "$out" "$HOME"
check "cx local dry: uuid line" bash -c 'grep -Eq "uuid: +$2 -> [0-9a-f-]{36}" <<<"$1"' _ "$out" "$C2"
out=$("$CLI" teleport "$C2" localhost --target-cwd "$HOME/cxdst" --clone 2>&1); rc=$?
check "cx clone: rc 0" test $rc -eq 0
NEWC=$(grep -Eo 'TELEPORTED: [0-9a-f-]+ -> [0-9a-f-]{36}' <<<"$out" | awk '{print $4}')
NF=$(ls "$HOME"/.codex/sessions/*/*/*/rollout-*-"$NEWC".jsonl 2>/dev/null | head -1)
check "cx clone: new id differs" test -n "$NEWC" -a "$NEWC" != "$C2"
check "cx clone: new rollout exists" test -f "$NF"
check "cx clone: meta new id" bash -c 'head -1 "$1" | grep -Eq "\"id\": *\"$2\""' _ "$NF" "$NEWC"
check "cx clone: cwd rebased" bash -c 'head -1 "$1" | grep -q "$2"' _ "$NF" "$HOME/cxdst"
check "cx clone: turn_id intact" grep -q "cccccccc-1111-2222-3333-999999999999" "$NF"
check "cx clone: source untouched" grep -q "/tmp/c2src" "$C2F"
check "cx clone: resume hint" bash -c 'grep -q "codex resume $2" <<<"$1"' _ "$out" "$NEWC"
check "cx clone: no index row" test ! -e "$HOME/.codex/session_index.jsonl"
cnt() { find "$HOME/.codex/sessions" -name "rollout-*-$1.jsonl" | wc -l | tr -d ' '; }
out=$("$CLI" teleport "$C2" localhost --target-cwd "$HOME/cxdst" --migrate --dry-run 2>&1)
check "cx migrate dry: no-op shown" bash -c 'grep -q "no-op" <<<"$1"' _ "$out"
out=$("$CLI" teleport "$C2" localhost --target-cwd "$HOME/cxdst" --migrate 2>&1); rc=$?
check "cx migrate: rc 0" test $rc -eq 0
check "cx migrate: no-op message" bash -c 'grep -q "no-op" <<<"$1"' _ "$out"
check "cx migrate: resume hint same id" bash -c 'grep -q "codex resume $2" <<<"$1"' _ "$out" "$C2"
check "cx migrate: no duplicate (count 1)" test "$(cnt "$C2")" = 1
out=$("$CLI" teleport "$C2" localhost --target-cwd "$HOME/cxdst" --migrate 2>&1)
check "cx migrate twice: still count 1" test "$(cnt "$C2")" = 1
check "cx migrate: source byte-identical/untouched" grep -q "/tmp/c2src" "$C2F"
# clone adds a new-id file; refuse if a rollout for the new id already exists
out=$("$CLI" teleport "$C2" localhost --target-cwd "$HOME/cxdst" --clone 2>&1)
NEW2=$(grep -Eo 'TELEPORTED: [0-9a-f-]+ -> [0-9a-f-]{36}' <<<"$out" | awk '{print $4}')
check "cx clone again: new distinct id" test -n "$NEW2" -a "$NEW2" != "$C2" -a "$NEW2" != "$NEWC"
check "cx clone again: one file for new id" test "$(cnt "$NEW2")" = 1

# 13. codex remote landing (dry-run plan text + shimmed ssh/rsync; no real network)
RX=cccccccc-1111-2222-3333-444444444444
mkdir -p "$HOME/.codex/sessions/2026/12/01"
RXF="$HOME/.codex/sessions/2026/12/01/rollout-2026-12-01T10-00-00-$RX.jsonl"
printf '{"type":"session_meta","payload":{"id":"%s","cwd":"/tmp/rxsrc"}}\n{"type":"turn","session_id":"%s"}\n' "$RX" "$RX" > "$RXF"
out=$("$CLI" teleport "$RX" somehost --target-cwd /tmp/rxdst --clone --dry-run 2>&1); rc=$?
check "cx remote dry: rc 0" test $rc -eq 0
check "cx remote dry: agent codex" bash -c 'grep -Eq "agent: +codex" <<<"$1"' _ "$out"
check "cx remote dry: codex target path" bash -c 'grep -Eq "~/.codex/sessions/[0-9]{4}/[0-9]{2}/[0-9]{2}" <<<"$1" && grep -Eq "rollout-[0-9T-]+-[0-9a-f-]{36}\.jsonl" <<<"$1"' _ "$out"
check "cx remote dry: spawn --agent codex --resume" bash -c 'grep -Eq -- "--agent codex --resume [0-9a-f-]{36}" <<<"$1"' _ "$out"
check "cx remote dry: not claude spawn" bash -c '! grep -q -- "--agent claude" <<<"$1"' _ "$out"
check "cx remote dry: probe names codex" bash -c 'grep -q "check agent-sessions, codex" <<<"$1"' _ "$out"
check "cx remote dry: no memory" bash -c 'grep -q "memory:.*none" <<<"$1"' _ "$out"
check "cx remote dry: no --model by default" bash -c '! grep -q -- "--model" <<<"$1"' _ "$out"
out=$("$CLI" teleport "$RX" somehost --target-cwd /tmp/rxdst --dry-run --model gpt-x 2>&1)
check "cx remote dry: explicit --model carried" bash -c 'grep -q -- "--model gpt-x" <<<"$1"' _ "$out"
out=$("$CLI" teleport "$OLD" somehost --target-cwd /tmp/rxdst --dry-run 2>&1)
check "claude remote dry: unchanged (claude spawn)" bash -c 'grep -q -- "--agent claude --resume" <<<"$1" && grep -q "check agent-sessions, claude" <<<"$1" && ! grep -q "agent: " <<<"$1"' _ "$out"

# shims: ssh <host> <cmd> runs <cmd> in a local "remote" HOME; rsync copies. Simulates the target.
# The remote-side PATH is deliberately NARROW (not the test host's real PATH): only a
# python3 dir + system dirs + $RH/.local/bin, where stub `agent-sessions`/`codex`/`claude`
# executables live (the probe's known-install-dirs fallback finds them there). This way the
# probe/spawn checks exercise the target-detection logic, not whatever happens to be
# installed on the machine running the test suite.
SHIM=$(mktemp -d); RH=$(mktemp -d)
mkdir -p "$RH/.local/bin"
for b in agent-sessions codex claude; do printf '#!/bin/sh\nexit 0\n' > "$RH/.local/bin/$b"; chmod +x "$RH/.local/bin/$b"; done
PYDIR=$(dirname "$(command -v python3)")
REMOTE_PATH="$PYDIR:/usr/bin:/bin:$RH/.local/bin"
cat > "$SHIM/ssh" <<SH
#!/bin/bash
shift; [[ "\$1" == "agent-sessions spawn "* ]] && { echo "SPAWN: \$1"; exit 0; }
HOME="$RH" PATH="$REMOTE_PATH" bash -c "\$1"
SH
cat > "$SHIM/rsync" <<'SH'
#!/bin/bash
args=(); for a in "$@"; do [[ "$a" == -* ]] || args+=("$a"); done
src="${args[0]}"; dst="${args[1]#*:}"; dst="${dst/#\~/$RH}"; mkdir -p "$(dirname "$dst")"
if [[ -d "$src" ]]; then cp -r "$src" "$dst"; else cp "$src" "$dst"; fi
SH
chmod +x "$SHIM/ssh" "$SHIM/rsync"
rhas() { find "$RH/.codex/sessions" -name "rollout-*-$1.jsonl" 2>/dev/null | wc -l | tr -d ' '; }
export RH
# migrate (same id) twice: second must refuse without --force, succeed with it, leave exactly one
out=$(PATH="$SHIM:$PATH" "$CLI" teleport "$RX" somehost --target-cwd /tmp/rxdst --migrate --allow-worktree 2>&1); rc=$?
check "cx remote send: ok" test $rc -eq 0
check "cx remote send: one rollout on target" test "$(rhas "$RX")" = 1
out=$(PATH="$SHIM:$PATH" "$CLI" teleport "$RX" somehost --target-cwd /tmp/rxdst --migrate 2>&1); rc=$?
check "cx remote re-send: refused" test $rc -ne 0
check "cx remote re-send: message" bash -c 'grep -q "already holds" <<<"$1" && grep -q -- "--force" <<<"$1"' _ "$out"
check "cx remote re-send: still one" test "$(rhas "$RX")" = 1
# a stale dup under a DIFFERENT date dir must also be caught and removed by --force
mkdir -p "$RH/.codex/sessions/2020/01/01"; cp "$RXF" "$RH/.codex/sessions/2020/01/01/rollout-2020-01-01T00-00-00-$RX.jsonl"
check "cx remote force setup: two copies" test "$(rhas "$RX")" = 2
out=$(PATH="$SHIM:$PATH" "$CLI" teleport "$RX" somehost --target-cwd /tmp/rxdst --migrate --force 2>&1); rc=$?
check "cx remote force: ok" test $rc -eq 0
check "cx remote force: collapsed to one" test "$(rhas "$RX")" = 1
check "cx remote force: no tmp left" test -z "$(find "$RH/.codex" -name '*.tmp')"
# clone: rewritten id, cwd rebased
out=$(PATH="$SHIM:$PATH" "$CLI" teleport "$RX" somehost --target-cwd /tmp/rxdst --clone 2>&1); rc=$?
NEWR=$(grep -o 'rollout-[0-9T-]*-[0-9a-f-]\{36\}' <<<"$out" | head -1 | grep -o '[0-9a-f-]\{36\}$')
check "cx remote clone: rc 0 + new id" test $rc -eq 0 -a -n "$NEWR"
CF=$(find "$RH/.codex/sessions" -name "rollout-*-$NEWR.jsonl" | head -1)
check "cx remote clone: spawn line --agent codex" bash -c 'grep -q -- "--agent codex --resume $2" <<<"$1"' _ "$out" "$NEWR"
check "cx remote clone: file landed" test -f "$CF"
check "cx remote clone: old id gone, cwd rebased" bash -c '! grep -q "$2" "$1" && grep -q "/tmp/rxdst" "$1"' _ "$CF" "$RX"

# Claude remote send (non-dry, over the same shims): regression pin for the `miss=$(grep ...)`
# fix (lib/teleport.sh) — under set -e/pipefail, grep's rc 1 when nothing is MISSING used to
# abort the function silently right after the probe, so every successful remote teleport died
# unnoticed. This must reach rc 0 and actually land the transcript + memory on the target.
CLSEND=99999999-8888-7777-6666-555555555555
seed -tmp-claudesrc "$CLSEND" /tmp/claudesrc
mkdir -p "$P/-tmp-claudesrc/memory"; echo claudemem > "$P/-tmp-claudesrc/memory/m.md"
out=$(PATH="$SHIM:$PATH" "$CLI" teleport "$CLSEND" somehost --target-cwd /tmp/rxdst --clone --allow-worktree 2>&1); rc=$?
check "claude remote send: rc 0" test $rc -eq 0
NEWC2=$(find "$RH/.claude/projects" -name '*.jsonl' 2>/dev/null | head -1)
check "claude remote send: transcript landed" test -n "$NEWC2" -a -f "$NEWC2"
check "claude remote send: memory landed" bash -c 'grep -q claudemem "$1" 2>/dev/null' _ "$RH"/.claude/projects/*/memory/m.md
rm -rf "$SHIM" "$RH"

echo; [[ $FAILS -eq 0 ]] && echo "ALL PASS" || { echo "$FAILS FAILED"; exit 1; }
