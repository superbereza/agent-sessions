# shellcheck shell=bash
# tmux backend for agent-sessions — sourced by bin/agent-sessions.
# A session = a detached tmux session "<prefix>—<title>" (cc— claude, cx— codex, <name>— others).
#
# Backend contract (every lib/backend-*.sh implements these; $AGENT / $AGENT_BIN are set for spawn):
#   <b>_spawn ABS_PATH TITLE SHOW_URL PROMPT   start a new session
#   <b>_ls                                     print running sessions
#   <b>_resolve QUERY                          print the backend id; rc 1 = none, rc 2 = ambiguous
#   <b>_send ID TEXT FROM                      deliver TEXT and submit it
#   <b>_kill ID  /  <b>_kill_all               close (processes included)
#   <b>_refresh ID                             claude: re-issue /remote-control, print the new URL
#   <b>_self_close                             close the session this process runs in
#   <b>_whoami                                 title of the session this process runs in

_tmux_prefixes() {   # "cc cx goose …" — one per known agent
    local a out=""
    for a in $AGENTS_CONFIGURED; do AGENT="$a"; known_agent "$a" && out+="$(ag tmux_prefix) "; done
    printf '%s' "$out"
}
_tmux_ours() {       # our sessions: <known prefix>—…
    local names p n
    names=$(tmux list-sessions -F '#{session_name}' 2>/dev/null || true)
    [[ -n "$names" ]] || return 0
    local prefs; prefs=$(_tmux_prefixes)
    while IFS= read -r n; do
        for p in $prefs; do [[ "$n" == "${p}${EM}"* ]] && { printf '%s\n' "$n"; break; }; done
    done <<< "$names"
}
_tmux_title() { printf '%s' "${1#*${EM}}"; }
_tmux_agent_of() {   # tmux name → agent name
    local pre="${1%%${EM}*}" a
    for a in $AGENTS_CONFIGURED; do AGENT="$a"; known_agent "$a" && [[ "$(ag tmux_prefix)" == "$pre" ]] && { echo "$a"; return 0; }; done
    return 1
}
_tmux_pane_pids() { tmux list-panes -s -t "=$1" -F '#{pane_pid}' 2>/dev/null || true; }

# Bracketed paste: the whole text lands as ONE paste (newlines don't submit early), then Enter.
_tmux_paste() {
    local target="$1" text="$2" buf="as-$$-$RANDOM"
    printf '%s' "$text" | tmux load-buffer -b "$buf" -
    tmux paste-buffer -p -d -b "$buf" -t "$target"
    sleep 0.4
}
_tmux_paste_submit() { _tmux_paste "$1" "$2"; tmux send-keys -t "$1" Enter; }

# claude only: is Remote Control registered (state file ~/.claude/sessions/<pid>.json has bridgeSessionId)?
_tmux_bridge_up() {
    local tn="$1" want="$2" pids
    pids=$(_tree_pids $(_tmux_pane_pids "$tn") | tr '\n' ' ')
    python3 - "$want" $pids <<'PY'
import glob, json, os, sys
want, pids = os.path.realpath(sys.argv[1]), {int(x) for x in sys.argv[2:]}
for f in glob.glob(os.path.expanduser("~/.claude/sessions/*.json")):
    try: d = json.load(open(f))
    except Exception: continue
    if d.get("pid") in pids or (not pids and d.get("cwd") and os.path.realpath(d["cwd"]) == want):
        sys.exit(0 if d.get("bridgeSessionId") else 1)
sys.exit(1)
PY
}

tmux_spawn() {
    local abs_path="$1" title="$2" show_url="$3" start_prompt="$4"
    command -v tmux >/dev/null || die "tmux not found"
    local pre; pre=$(ag tmux_prefix)
    local final="$title" i=2
    while tmux list-sessions -F '#{session_name}' 2>/dev/null | grep -qxF -- "${pre}${EM}${final}"; do
        final="${title}-${i}"; ((i++))
    done
    local tn="${pre}${EM}${final}"
    ag args "$final"
    local cmd; cmd=$(printf '%q ' "$AGENT_BIN" "${AGENT_ARGS[@]}")
    tmux new-session -d -s "$tn" -c "$abs_path" -x 200 -y 50
    tmux send-keys -t "$tn" "$cmd" Enter

    local re pane ready=0; re=$(ag ready_re)
    if [[ -n "$re" ]]; then
        for _ in $(seq 1 80); do
            pane=$(tmux capture-pane -p -J -t "$tn" -S -200 2>/dev/null || true)
            printf '%s' "$pane" | grep -qE "$re" && { ready=1; break; }
            sleep 0.5
        done
        (( ready )) || { echo "$PROG: $AGENT didn't reach ready state in 40s — check: tmux attach -t '$tn'" >&2
                         tmux capture-pane -p -J -t "$tn" -S -25 >&2 2>/dev/null || true; exit 1; }
    else
        sleep 3; ready=1
    fi

    local url="" rc_active=0 confirmed=0 iters
    if ag has_rc; then
        iters=$(awk -v t="$URL_TIMEOUT_S" -v s="$POLL_INTERVAL_S" 'BEGIN{print int(t/s)}')
        for _ in $(seq 1 "$iters"); do
            pane=$(tmux capture-pane -p -J -t "$tn" -S -200 2>/dev/null || true)
            if (( !confirmed )) && printf '%s' "$pane" | grep -q 'Enable Remote Control'; then
                tmux send-keys -t "$tn" Enter; confirmed=1; sleep 0.5; continue
            fi
            printf '%s' "$pane" | grep -qiE 'Remote Control active|remote-control is active' && rc_active=1
            (( rc_active )) || { _tmux_bridge_up "$tn" "$abs_path" && rc_active=1; }
            [[ -z "$url" ]] && url=$(printf '%s' "$pane" | grep -oE "$URL_RE" | tail -1 || true)
            if (( rc_active )) && { (( !show_url )) || [[ -n "$url" ]]; }; then break; fi
            sleep "$POLL_INTERVAL_S"
        done
    fi

    local bre; bre=$(ag blocked_re)
    if [[ -n "$bre" ]] && tmux capture-pane -p -J -t "$tn" -S -60 2>/dev/null | grep -qE "$bre"; then
        echo "$PROG: $AGENT is waiting on a startup dialog — the seed prompt was NOT sent. Look: tmux attach -t '$tn'" >&2
        tmux capture-pane -p -J -t "$tn" -S -20 2>/dev/null | grep -v '^[[:space:]]*$' >&2 || true
        exit 1
    fi

    local prompt_sent=0
    if [[ -n "$start_prompt" ]] && { (( rc_active )) || ! ag has_rc; }; then
        _tmux_paste_submit "$tn" "$start_prompt"; prompt_sent=1
    fi

    printf 'SESSION: %s\n' "$final"
    printf 'AGENT:   %s\n' "$AGENT"
    printf 'BACKEND: tmux (%s)\n' "$tn"
    print_status "$rc_active" "$show_url" "$url" "$final" "check: tmux attach -t '$tn'"
    printf "ATTACH:  tmux attach -t '%s'\n" "$tn"
    (( prompt_sent )) && printf 'PROMPT:  sent (%d chars)\n' "${#start_prompt}"
    if ag has_rc && (( !rc_active )); then
        echo "$PROG: --- last 30 lines of '$tn' ---" >&2
        tmux capture-pane -p -J -t "$tn" -S -30 2>/dev/null >&2 || true
        exit 1
    fi
}

tmux_ls() {
    local n rows=0
    while IFS= read -r n; do
        [[ -n "$n" ]] || continue
        (( rows++ )) || printf '%-46s  %-7s  %s\n' SESSION AGENT PATH
        printf '%-46s  %-7s  %s\n' "$(_tmux_title "$n")" "$(_tmux_agent_of "$n" || echo '?')" \
            "$(tmux display-message -p -t "=$n:" '#{session_path}' 2>/dev/null)"
    done < <(_tmux_ours)
    (( rows )) || echo "(no agent-sessions tmux sessions running)"
}

# Accepts the full tmux name, the title, or a bare tail after "device/".
tmux_resolve() {
    local q="$1" names n
    local -a hits=()
    names=$(_tmux_ours)
    if [[ -n "${OPT_agent:-}" && -n "$names" ]]; then
        local pre; AGENT="$OPT_agent"; pre=$(ag tmux_prefix)
        names=$(printf '%s\n' "$names" | grep -F -- "${pre}${EM}" || true)
    fi
    [[ -n "$names" ]] || { echo "no agent tmux sessions running"; return 1; }
    while IFS= read -r n; do [[ "$n" == "$q" ]] && { printf '%s\n' "$n"; return 0; }; done <<< "$names"
    while IFS= read -r n; do [[ "$(_tmux_title "$n")" == "$q" ]] && hits+=("$n"); done <<< "$names"
    if (( ${#hits[@]} == 0 )); then
        while IFS= read -r n; do [[ "$(_tmux_title "$n")" == *"/$q" ]] && hits+=("$n"); done <<< "$names"
    fi
    if (( ${#hits[@]} == 1 )); then printf '%s\n' "${hits[0]}"; return 0; fi
    if (( ${#hits[@]} > 1 )); then
        echo "ambiguous session '$q' — matches:"; printf '  %s\n' "${hits[@]}"; echo "be more specific (use the full tmux name)."
        return 2
    fi
    echo "no such tmux session: $q"; return 1
}

# Type only when it is safe: the agent is running and its own empty input line is on the screen
# (lib/tmux_guard.py). Otherwise Enter could accept a dialog, or a bare shell would run the text.
# Refusal = exit 1, nothing typed. OPT_force=1 skips the checks.
tmux_send() {
    local tn="$1" text="$2" from="${3:-}" title agent why rc=0 checked=1
    title=$(_tmux_title "$tn"); agent=$(_tmux_agent_of "$tn" || echo '?')
    local look="look first: tmux attach -t '$tn'"
    _guard() { python3 "$SCRIPT_ROOT/lib/tmux_guard.py" "$1" "=$tn:" "$agent" 2>&1; }
    if [[ -n "${OPT_force:-}" ]]; then
        checked=0
    else
        why=$(_guard check) || rc=$?
        case $rc in
            0) ;;
            2) checked=0; echo "note: $why — sending without looking for a dialog" >&2 ;;
            *) die "send: NOT sent to '$title': $why — $look (--force sends anyway)" ;;
        esac
    fi
    if tmux capture-pane -p -J -t "=$tn:" -S -3 2>/dev/null | grep -q 'esc to interrupt'; then
        echo "note: '$title' is busy — the message will queue" >&2
    fi
    if (( checked )); then
        _tmux_paste "=$tn:" "$text"
        # A dialog may have opened since the check: press Enter only when our text is in the input line.
        why=$(_guard wait-draft) || die "send: NOT submitted to '$title': $why — Enter not pressed, the text may be left there; $look"
        tmux send-keys -t "=$tn:" Enter
        why=$(_guard wait-sent) || die "send: '$title' did not take the message, it is still in the input line — $look"
    else
        _tmux_paste_submit "=$tn:" "$text"
    fi
    echo "sent to $title (${#text} chars${from:+, from $from})"
}

tmux_kill() {
    local tn="$1" pids
    pids=$(_tree_pids $(_tmux_pane_pids "$tn"))     # BEFORE kill: claude survives SIGHUP and orphans
    tmux kill-session -t "=$tn" && echo "killed: $(_tmux_title "$tn")"
    [[ -n "$pids" ]] && _kill_pids $pids
    return 0
}

tmux_kill_all() {
    local n any=0
    while IFS= read -r n; do [[ -n "$n" ]] && { tmux_kill "$n"; any=1; }; done < <(_tmux_ours)
    (( any )) || echo "(no agent-sessions tmux sessions to kill)"
}

tmux_refresh() {
    local tn="$1" old url="" pane cand iters
    [[ "$(_tmux_agent_of "$tn")" == claude ]] || die "refresh: only Claude sessions have Remote Control"
    old=$(tmux capture-pane -p -J -t "=$tn:" -S -300 | grep -oE "$URL_RE" | tail -1 || true)
    tmux send-keys -t "=$tn:" '/remote-control' Enter
    iters=$(awk -v t="$URL_TIMEOUT_S" -v s="$POLL_INTERVAL_S" 'BEGIN{print int(t/s)}')
    for _ in $(seq 1 "$iters"); do
        pane=$(tmux capture-pane -p -J -t "=$tn:" -S -300 2>/dev/null || true)
        cand=$(printf '%s' "$pane" | grep -oE "$URL_RE" | tail -1 || true)
        [[ -n "$cand" && "$cand" != "$old" ]] && { url="$cand"; break; }
        sleep "$POLL_INTERVAL_S"
    done
    printf 'SESSION: %s\n' "$(_tmux_title "$tn")"
    if [[ -n "$url" ]]; then printf 'URL:     %s\n' "$url"
    else printf 'URL:     <no new URL within %ss — old still: %s>\n' "$URL_TIMEOUT_S" "${old:-none}"; fi
    [[ -n "$url" ]] || exit 1
}

tmux_whoami() {
    local s; s=$(tmux display-message -p '#{session_name}' 2>/dev/null) || return 1
    [[ "$s" == *"${EM}"* ]] && _tmux_title "$s" || printf '%s' "$s"
}

tmux_rename() {   # TMUX_SESSION_NAME NEW_TITLE — registry-free rename via tmux rename-session
    local old="$1" title="$2" pre new agent
    pre="${old%%${EM}*}"
    new="${pre}${EM}${title}"
    tmux rename-session -t "=$old" "$new" || die "rename: 'tmux rename-session' failed"
    agent=$(_tmux_agent_of "$old" 2>/dev/null || true)
    [[ "$agent" == claude ]] && \
        echo "rename: the tmux session is renamed; a Claude RC chat (if any) keeps its old name — RC relaunch is herdr-only" >&2
    return 0
}

tmux_self_close() {
    local self pids
    self=$(tmux display-message -p '#{session_name}' 2>/dev/null)
    [[ -n "$self" ]] || die "self-close: not inside a tmux session"
    echo "self-close: killing tmux session '$self' …"
    pids=$(_tree_pids $(_tmux_pane_pids "$self"))
    tmux kill-session -t "=$self"
    [[ -n "$pids" ]] && _kill_pids $pids
    return 0
}
