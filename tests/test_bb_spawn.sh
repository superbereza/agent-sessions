#!/usr/bin/env bash
# `agent-sessions spawn/move --backend bb`: model, effort and permission mode must reach bb.
# A stub `bb` records its arguments; temp HOME, no real bb server.
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$REPO/bin/agent-sessions"
FAILS=0
ok()   { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAILS=$((FAILS+1)); }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else fail "$name"; fi; }
has()   { grep -qF -- "$1" "$T/bb.log"; }
hasnt() { ! has "$1"; }
line()  { grep -nm1 -F -- "$1" "$T/bb.log" | cut -d: -f1; }

T=$(mktemp -d); export T HOME="$T/home"
unset TMUX TMUX_PANE BB_THREAD_ID HERDR_ENV HERDR_PANE_ID AGENT_SESSIONS_CONFIG XDG_CONFIG_HOME
trap 'rm -rf "$T"' EXIT
CONF="$HOME/.config/agent-sessions/config.toml"
mkdir -p "$T/bin" "$HOME/.bb" "$HOME/proj" "$(dirname "$CONF")"
export PATH="$T/bin:$PATH" BB_DB="$HOME/.bb/bb.db"
cat > "$T/bin/bb" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$T/bb.log"
case "$1 $2" in
    "project list")  echo '[{"id":"prj_1","name":"proj","sources":[{"path":"'"$HOME"'/proj","isDefault":true}]}]' ;;
    "thread spawn")  echo '{"id":"thr_new"}' ;;
    "thread update") exit "${STUB_UPDATE_RC:-0}" ;;
    *) echo '{}' ;;
esac
STUB
printf '#!/bin/sh\necho "LISTEN 0 511 127.0.0.1:38886 0.0.0.0:*"\n' > "$T/bin/ss"
printf '#!/bin/sh\n' | tee "$T/bin/claude" > "$T/bin/codex"
chmod +x "$T"/bin/*
python3 - "$BB_DB" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("create table threads(id, project_id, archived_at, deleted_at, model_override, reasoning_level_override)")
c.execute("create table events(thread_id, type, sequence, provider_thread_id, data)")
for tid, arch, uuid in (("thr_new", None, "uuid-new"), ("thr_old", 1, "uuid-old")):
    c.execute("insert into threads values(?,'prj_1',?,null,null,null)", (tid, arch))
    c.execute("insert into events values(?,'thread/identity',1,?,'{}')", (tid, uuid))
c.commit()
PY
echo '{}' > "$HOME/.claude.json"; mkdir -p "$HOME/.codex"; : > "$HOME/.codex/config.toml"
conf()  { printf '%s\n' "$@" > "$CONF"; }
spawn() { : > "$T/bb.log"; out=$("$CLI" --backend bb spawn "$HOME/proj" "t/x" --prompt hi "$@" 2>&1); rc=$?; }
conf ''

spawn --model opus --effort high
check "effort: exit 0" test $rc -eq 0
check "effort: passed as reasoning level" has "--reasoning-level high"
check "model: still passed" has "--model opus"
check "no mode given: auto" has "--permission-mode auto"

spawn
check "nothing given: thread created" has "thread spawn"
check "nothing given: no reasoning level" hasnt "--reasoning-level"
check "nothing given: no model" hasnt "--model"

for pair in bypass:full bypassPermissions:full full:full auto:auto acceptEdits:accept-edits accept-edits:accept-edits; do
    spawn --permission-mode "${pair%%:*}"
    check "mode ${pair%%:*} -> ${pair##*:}" has "--permission-mode ${pair##*:} "
done
for m in plan default read-only nonsense; do
    spawn --permission-mode "$m"
    check "mode $m: refused" test $rc -ne 0
    check "mode $m: no thread created" hasnt "thread spawn"
    check "mode $m: names the mode" grep -qF "'$m'" <<<"$out"
done
spawn --agent codex --permission-mode bypass --effort xhigh
check "codex: mode passed" has "--permission-mode full "
check "codex: effort passed" has "--reasoning-level xhigh"

conf '[agents.claude]' 'model = "sonnet"' 'effort = "low"' 'permission_mode = "bypass"'
spawn
check "settings: model used" has "--model sonnet"
check "settings: effort used" has "--reasoning-level low"
check "settings: mode is NOT raised to full" has "--permission-mode auto"
spawn --effort max
check "flag beats settings" has "--reasoning-level max"

# a bb thread already owns the conversation -> it is reused, not spawned
spawn --resume uuid-old
check "reuse: no new thread" hasnt "thread spawn"
check "reuse: settings don't overwrite the thread's own model/effort" hasnt "thread update"
conf ''
spawn --resume uuid-old --model opus --effort high
check "reuse: model and effort applied" has "thread update thr_old --model opus --reasoning-level high"
check "reuse: applied before the prompt" test "$(line 'thread update')" -lt "$(line 'thread tell')"
STUB_UPDATE_RC=1 spawn --resume uuid-old --effort high
check "reuse: failed update is reported" grep -q "warning" <<<"$out"
spawn --resume uuid-old --permission-mode bypass
check "reuse: mode goes with the first message" has "thread tell thr_old hi --mode queue --permission-mode full"
: > "$T/bb.log"; out=$("$CLI" --backend bb spawn "$HOME/proj" t/x --resume uuid-old --permission-mode bypass 2>&1)
check "reuse without a message: says the mode was not applied" grep -q "warning.*permission mode" <<<"$out"
spawn --resume uuid-old --permission-mode plan
check "reuse, unsupported mode: thread untouched" hasnt "thread unarchive"

# move: an unsupported mode must be refused BEFORE the source is stopped
mvtest() {   # MODE — the CLI's own cmd_move, with a faked source backend
    : > "$T/bb.log"; rm -f "$T/killed"
    out=$(MODE="$1" bash -c '
        src="$0"; set -- help; source "$src" >/dev/null; set +e
        backend_available() { :; }; resolve_any() { R_BACKEND=herdr; R_ID=w1:p1; }
        _move_info() { printf "uuid-mv\t%s\tt/mv\tclaude\tauto\thigh\t%s\n" "$HOME/proj" "$MODE"; }
        herdr_kill() { touch "$T/killed"; }; sleep() { :; }; _move_dedupe() { :; }
        cmd_move mv --to bb' "$CLI" 2>&1); rc=$?
}
mvtest plan
check "move, unsupported mode: refused" test $rc -ne 0
check "move, unsupported mode: names it" grep -qF "'plan'" <<<"$out"
check "move, unsupported mode: source not stopped" test ! -e "$T/killed"
mvtest bypass
check "move: source stopped" test -e "$T/killed"
check "move: mode carried" has "--permission-mode full "
check "move: recover command keeps them" grep -q "recover: .*--effort high --permission-mode bypass" <<<"$out"
check "move: effort carried" has "--reasoning-level high"
echo; (( FAILS == 0 )) && echo "all passed" || { echo "$FAILS failed"; exit 1; }
