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
check "detect: codex rollout is source" bash -c 'grep -qF "source:      $2" <<<"$1"' _ "$out" "$CXF"
check "detect: codex cwd detected" bash -c 'grep -q "cwd /tmp/cxsrc" <<<"$1"' _ "$out"
out=$("$CLI" teleport "$OLD" localhost --target-cwd /tmp/cldst --dry-run 2>&1); rc=$?
check "detect: claude-only resolves claude" bash -c 'grep -Eq "agent: +claude" <<<"$1"' _ "$out"
out=$("$CLI" teleport "$NONE" localhost --dry-run 2>&1); rc=$?
check "detect: neither -> error" test $rc -ne 0
check "detect: error names both stores" bash -c 'grep -q "~/.claude" <<<"$1" && grep -q "~/.codex" <<<"$1"' _ "$out"

# 11b. fix round: newest wins, non-dry guard, both/neither stores
mkdir -p "$HOME/.codex/sessions/2026/12/20"
CXF2="$HOME/.codex/sessions/2026/12/20/rollout-2026-12-20T10-00-00-$CX.jsonl"
printf '{"type":"session_meta","payload":{"id":"%s","cwd":"/tmp/cxnew"}}\n' "$CX" > "$CXF2"
touch -d '2026-12-01' "$CXF"; touch -d '2026-12-10' "$CXF2"
out=$("$CLI" teleport "$CX" localhost --dry-run 2>&1)
check "detect: newest rollout wins" bash -c 'grep -qF "source:      $2" <<<"$1"' _ "$out" "$CXF2"
touch -d '2026-12-15' "$CXF"; touch -d '2026-12-10' "$CXF2"
out=$("$CLI" teleport "$CX" localhost --dry-run 2>&1)
check "detect: newest wins after mtime flip" bash -c 'grep -qF "source:      $2" <<<"$1"' _ "$out" "$CXF"
out=$("$CLI" teleport "$CX" somehost --target-cwd /tmp/cxdst 2>&1); rc=$?
check "codex non-dry remote: refused" test $rc -ne 0
check "codex non-dry remote: message" bash -c 'grep -q "not wired yet" <<<"$1"' _ "$out"
check "codex non-dry remote: nothing written" test ! -e "$P/-tmp-cxdst"
out=$("$CLI" teleport "$CX" localhost --dry-run 2>&1)
check "codex dry-run: no guard message" bash -c '! grep -q "not wired yet" <<<"$1"' _ "$out"
# both stores hold the id -> claude, deterministically
BOTH=bbbbbbbb-1111-2222-3333-444444444444
seed -tmp-both "$BOTH" /tmp/both
printf '{"type":"session_meta","payload":{"cwd":"/tmp/bothcx"}}\n' > "$HOME/.codex/sessions/2026/12/19/rollout-2026-12-19T11-00-00-$BOTH.jsonl"
out=$("$CLI" teleport "$BOTH" localhost --target-cwd /tmp/bothdst --dry-run 2>&1); rc=$?
check "detect: both stores rc 0" test $rc -eq 0
check "detect: both stores -> claude" bash -c 'grep -Eq "agent: +claude" <<<"$1" && grep -q "$2/-tmp-both/$3.jsonl" <<<"$1"' _ "$out" "$P" "$BOTH"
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
check "cx clone: new rollout exists" test -f "$NF"
check "cx clone: meta new id" bash -c 'head -1 "$1" | grep -Eq "\"id\": *\"$2\""' _ "$NF" "$NEWC"
check "cx clone: cwd rebased" bash -c 'head -1 "$1" | grep -q "$2"' _ "$NF" "$HOME/cxdst"
check "cx clone: turn_id intact" grep -q "cccccccc-1111-2222-3333-999999999999" "$NF"
check "cx clone: source untouched" grep -q "/tmp/c2src" "$C2F"
check "cx clone: resume hint" bash -c 'grep -q "codex resume $2" <<<"$1"' _ "$out" "$NEWC"
check "cx clone: no index row" test ! -e "$HOME/.codex/session_index.jsonl"
out=$("$CLI" teleport "$C2" localhost --target-cwd "$HOME/cxdst" --migrate 2>&1); rc=$?
check "cx migrate: rc 0" test $rc -eq 0
MF=$(ls "$HOME"/.codex/sessions/$(date +%Y/%m/%d)/rollout-*-"$C2".jsonl 2>/dev/null | head -1)
check "cx migrate: same id in today's dir" test -f "$MF"
check "cx migrate: byte-identical" cmp -s "$MF" "$C2F"
# refuse existing without --force: pin the timestamp with a date shim
SHIM=$(mktemp -d); REALDATE=$(command -v date)
printf '#!/bin/sh\nif [ "$1" = "+%%Y-%%m-%%dT%%H-%%M-%%S" ]; then echo 2026-12-19T12-00-00; else exec %s "$@"; fi\n' "$REALDATE" > "$SHIM/date"; chmod +x "$SHIM/date"
C3=dddddddd-1111-2222-3333-444444444444
mkdir -p "$HOME/.codex/sessions/2026/11/02"
C3F="$HOME/.codex/sessions/2026/11/02/rollout-2026-11-02T10-00-00-$C3.jsonl"
printf '{"type":"session_meta","payload":{"id":"%s","cwd":"/tmp/c3src"}}\n' "$C3" > "$C3F"
TD="$HOME/.codex/sessions/$(date +%Y/%m/%d)"; mkdir -p "$TD"
EX="$TD/rollout-2026-12-19T12-00-00-$C3.jsonl"
echo OLD > "$EX"; touch -t 202601010000 "$EX"
out=$(PATH="$SHIM:$PATH" "$CLI" teleport "$C3" localhost --target-cwd "$HOME/cxdst" --migrate --dry-run 2>&1)
check "cx existing dry: would refuse" bash -c 'grep -q "would refuse" <<<"$1"' _ "$out"
out=$(PATH="$SHIM:$PATH" "$CLI" teleport "$C3" localhost --target-cwd "$HOME/cxdst" --migrate 2>&1); rc=$?
check "cx refuse-existing: rc!=0" test $rc -ne 0
check "cx refuse-existing: untouched" bash -c '[[ $(cat "$1") == OLD ]]' _ "$EX"
out=$(PATH="$SHIM:$PATH" "$CLI" teleport "$C3" localhost --target-cwd "$HOME/cxdst" --migrate --force 2>&1)
check "cx --force: overwrites" cmp -s "$EX" "$C3F"
rm -rf "$SHIM"

echo; [[ $FAILS -eq 0 ]] && echo "ALL PASS" || { echo "$FAILS FAILED"; exit 1; }
