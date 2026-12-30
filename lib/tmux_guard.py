#!/usr/bin/env python3
"""Is it safe to type a message into this tmux pane? Used by tmux_send (lib/backend-tmux.sh).

  tmux_guard.py check TARGET AGENT        look now
  tmux_guard.py wait-draft TARGET AGENT   after the paste: wait until the text shows in the input line
  tmux_guard.py wait-sent TARGET AGENT    after Enter: wait until the text has left the input line
Exit 0 = go on; 1 = don't (the reason is on stdout); 2 = this agent's screen can't be checked.

It doesn't try to know every dialog. It demands the one good picture — the agent's own input line,
empty, with the cursor in it and no menu asking for Enter — and refuses anything else:

  ────────────────────
  ❯ Try "fix typecheck errors"      ← dim text is a placeholder, normal text is somebody's draft
  ────────────────────
"""
import re
import subprocess
import sys
import time

PROMPT = {"claude": "❯", "codex": "›"}      # Claude's "!" (shell mode) must not match: it runs the text
SHELLS = {"sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "ash", "login"}
RULE = re.compile(r"─{20}")
MENU = re.compile(r"\benter (to )?(confirm|select|submit|continue)\b|\besc (to )?(cancel|dismiss)\b", re.I)
TYPE_OK = re.compile(r"type to continue", re.I)   # a banner that typing dismisses; re-checked before Enter
SGR = re.compile(r"\x1b\[([0-9;:]*)m")
OTHER_ESC = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[()][A-Z0-9]|\x1b\[[0-9;?]*[A-Za-ln-z]|[\x0e\x0f]")
WAIT_S = 3.0


def parse(line, dim=False):
    """→ (plain text, the same without dim characters, dim state at the end of the line)"""
    plain, bright, pos = "", "", 0
    line = OTHER_ESC.sub("", line)
    for m in list(SGR.finditer(line)) + [None]:
        chunk = line[pos:m.start() if m else len(line)]
        plain += chunk
        bright += "" if dim else chunk
        if m is None:
            break
        pos = m.end()
        codes = (m.group(1) or "0").split(";")
        i = 0
        while i < len(codes):
            c = codes[i]
            if c in ("38", "48", "58"):          # colour arguments: 38;5;N or 38;2;R;G;B
                i += 3 if codes[i + 1:i + 2] == ["5"] else 5
                continue
            if c == "2":
                dim = True
            elif c in ("", "0", "22"):
                dim = False
            i += 1
    return plain, bright, dim


def classify(screen, agent, cursor_y, cursor_visible, command, in_mode=False):
    """→ (state, reason); state: ready | draft | blocked | gone | unknown"""
    if command.lstrip("-") in SHELLS:
        return "gone", f"no agent is running there, only a shell ({command})"
    if in_mode:
        return "blocked", "the pane is in tmux scroll/copy mode"
    if agent not in PROMPT:
        return "unknown", f"no screen check for agent '{agent}'"
    rows, dim = [], False
    for line in screen.split("\n"):
        plain, bright, dim = parse(line, dim)
        rows.append((plain, bright))
    rules = [i for i, (p, _) in enumerate(rows) if p.startswith("─") and RULE.search(p)]
    if len(rules) < 2 or rules[-1] - rules[-2] < 2:
        return "blocked", "its input line is not on the screen (a dialog?)"
    top, bottom = rules[-2], rules[-1]
    if not rows[top + 1][0].startswith(PROMPT[agent]):
        return "blocked", "its input line is not in the normal mode"
    above = [p for p, _ in rows[:top] if p.strip()][-3:]
    below = [p for p, _ in rows[bottom + 1:]]
    if any(MENU.search(p) and not TYPE_OK.search(p) for p in above + below):
        return "blocked", "it is waiting on a dialog or a menu"
    if not cursor_visible or not top < cursor_y < bottom:
        return "blocked", "the cursor is not in its input line (a dialog?)"
    typed = rows[top + 1][1].replace(PROMPT[agent], "", 1) + "".join(b for _, b in rows[top + 2:bottom])
    if typed.replace("\xa0", " ").strip():
        return "draft", "there is unsent text in its input line"
    return "ready", ""


def tmux(*args):
    r = subprocess.run(["tmux", *args], capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"tmux: {r.stderr.strip()}")
    return r.stdout


def look(target, agent):
    fmt = "#{cursor_y}\t#{cursor_flag}\t#{pane_in_mode}\t#{pane_current_command}"
    y, visible, mode, command = tmux("display-message", "-p", "-t", target, fmt).rstrip("\n").split("\t")
    screen = tmux("capture-pane", "-p", "-e", "-t", target)
    return classify(screen, agent, int(y), visible == "1", command, mode != "0")


def main():
    action, target, agent = sys.argv[1:4]
    state, why = look(target, agent)
    if action == "check":
        ok = state == "ready"
    else:
        # wait-draft: only "draft" lets us press Enter. wait-sent: only a draft that stays is a failure
        # (a dialog right after Enter means the agent took the message and is already working).
        done = (lambda s: s == "draft") if action == "wait-draft" else (lambda s: s != "draft")
        end = time.monotonic() + WAIT_S
        while not (ok := done(state)) and state != "unknown" and time.monotonic() < end:
            time.sleep(0.15)
            state, why = look(target, agent)
    if state == "unknown":
        print(why)
        return 2
    if not ok:
        print(why or "the text did not appear in its input line")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
