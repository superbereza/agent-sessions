# shellcheck shell=bash
# autoresolve — catch startup prompts that would eat keystrokes or block an
# agent launch, and answer them so a spawn doesn't hang.  **ADD A RULE = add a
# line to `_autoresolve_rules`** below. Sourced by bin/agent-sessions; uses `_H`
# (herdr runner) and `$PROG` from there.
#
# Rule format:  <scope>|<ERE pattern>|<send-keys args>
#   scope   `shell` = a login-shell prompt shown BEFORE the agent command is
#                     typed (e.g. oh-my-zsh's update prompt — it eats the first
#                     keystroke of the command, turning `claude` into `laude`).
#           `agent` = a dialog the agent itself shows after it starts.
#   pattern ERE matched against the pane's visible text.
#           (codex cwd picker: "Use session directory / Use current directory /
#           Always use current directory" -> option 2 = current directory)
#   keys    passed to `herdr pane send-keys` (e.g. `n enter`, `esc`, `1 enter`).
#
# Keep only clearly-safe, non-destructive answers here. Risky ones are left
# commented for the owner to enable deliberately (see the bottom of the list).
_autoresolve_rules() {
cat <<'RULES'
shell|\[oh-my-zsh\] Would you like to update\? \[Y/n\]|n enter
agent|Teach auto mode about your environment|esc
agent|Use current directory \(|2 enter
RULES
# Enable deliberately (uncomment, mind the trade-off):
#   agent|Do you trust the files in this (folder|directory)|enter   # auto-trusts the cwd
#   agent|Resume (this conversation|session)\?|1 enter              # 1 = keep history (2 discards!)
}

# Read PANE's visible text; fire any matching rule of SCOPE. rc0 if it acted.
autoresolve_tick() {   # PANE SCOPE
    local pane="$1" scope="$2" screen acted=1 rscope pat keys
    screen=$(_H pane read "$pane" --source visible --lines 40 2>/dev/null) || return 1
    while IFS='|' read -r rscope pat keys; do
        [[ "$rscope" == "$scope" && -n "$pat" ]] || continue
        if printf '%s' "$screen" | grep -qE "$pat"; then
            # shellcheck disable=SC2086
            _H pane send-keys "$pane" $keys >/dev/null 2>&1 \
                && { acted=0; echo "$PROG: autoresolve dismissed a '$scope' startup prompt in $pane" >&2; }
        fi
    done < <(_autoresolve_rules)
    return $acted
}

# Settle shell prompts before the agent command is typed (a few quick ticks —
# oh-my-zsh prints its prompt a beat after the shell starts).
autoresolve_settle_shell() {   # PANE
    local pane="$1" i
    for i in 1 2 3; do
        autoresolve_tick "$pane" shell || true
        sleep 0.5
    done
}
