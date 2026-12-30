#!/usr/bin/env bash
# `agent-sessions send` into tmux, end to end: a private tmux server and a fake TUI. Temp HOME.
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLI="$REPO/bin/agent-sessions"
FAILS=0
ok()   { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAILS=$((FAILS+1)); }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else fail "$name"; fi; }

T=$(mktemp -d); export HOME="$T/home" TMUX_TMPDIR="$T"; mkdir -p "$HOME/.config"
unset TMUX TMUX_PANE BB_THREAD_ID HERDR_ENV HERDR_PANE_ID
trap 'tmux kill-server 2>/dev/null; rm -rf "$T"' EXIT

# Fake agent: draws an input line, logs every submitted message. argv: MODE LOG
cat > "$T/tui.py" <<'PY'
import os, sys, tty
mode, log = sys.argv[1:3]
tty.setraw(0)
buf = "my draft" if mode == "draft" else ""
R = "─" * 80
def draw():
    out = "\x1b[2J\x1b[H\x1b[?2004h"
    if mode == "dialog" or (mode == "dialog-after-paste" and buf):
        out += "Do you want to proceed?\r\n❯ 1. Yes\r\n  2. No\r\n esc to cancel\x1b[?25l"
    else:
        out += f"{R}\r\n❯ {buf or chr(27) + '[2mTry something' + chr(27) + '[0m'}\r\n{R}\r\n  status\x1b[2;{3 + len(buf)}H\x1b[?25h"
    sys.stdout.write(out); sys.stdout.flush()
draw()
while True:
    d = os.read(0, 65536).decode()
    d = d.replace("\x1b[200~", "").replace("\x1b[201~", "")
    enter = d.endswith("\r"); buf += d.rstrip("\r").replace("\r", " ").replace("\n", " ")
    if enter and mode != "stuck":
        open(log, "a").write(f"SUBMIT {buf}\n"); buf = ""
    draw()
PY
start() { : > "$T/$1.log"; tmux new-session -d -s "cc—$1" -x 100 -y 20 "python3 $T/tui.py $1 $T/$1.log"; }
send()  { out=$("$CLI" --backend tmux send --raw "$@" 2>&1); rc=$?; }
for m in idle draft dialog dialog-after-paste stuck; do start $m; done
tmux new-session -d -s "cc—shell" -x 100 -y 20 "sh"
tmux new-session -d -s "cc—scroll" -x 100 -y 20 "python3 $T/tui.py scroll $T/scroll.log"; : > "$T/scroll.log"
sleep 1.5; tmux copy-mode -t "=cc—scroll:"

send idle "hello there";  check "idle: exit 0" test $rc -eq 0
check "idle: submitted" grep -qx "SUBMIT hello there" "$T/idle.log"
send draft "hello";       check "draft: refused" test $rc -ne 0
check "draft: nothing submitted" test ! -s "$T/draft.log"
check "draft: says why" grep -q "unsent text" <<<"$out"
send dialog "hello";      check "dialog: refused" test $rc -ne 0
check "dialog: nothing pressed" test ! -s "$T/dialog.log"
send dialog-after-paste "hello"; check "dialog opened meanwhile: refused" test $rc -ne 0
check "dialog opened meanwhile: Enter not pressed" test ! -s "$T/dialog-after-paste.log"
send shell "touch $T/pwned"; check "shell: refused" test $rc -ne 0
check "shell: command not run" test ! -e "$T/pwned"
send scroll "hello";      check "scroll mode: refused" test $rc -ne 0
send stuck "hello";       check "Enter ignored: reported as failure" test $rc -ne 0
out=$("$CLI" --backend tmux send --raw --force draft " forced" 2>&1); rc=$?
check "--force: sent anyway" grep -qx "SUBMIT my draft forced" "$T/draft.log"
echo; (( FAILS == 0 )) && echo "all passed" || { echo "$FAILS failed"; exit 1; }
