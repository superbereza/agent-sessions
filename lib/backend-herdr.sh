# shellcheck shell=bash
# herdr backend for agent-sessions — sourced by bin/agent-sessions.  https://herdr.dev
# A session = a herdr workspace (label = title without rc_prefix) whose root pane runs one agent.
# Agents herdr knows (--kind claude|codex|…) are started with `herdr agent start <name>` → stable
# agent NAME, status, prompt delivery. Others run as a plain command in the pane (`pane run`).
# On top of herdr we add: launch flags per agent, folder pre-trust, seed prompt, the from/reply
# header, a registry of launch parameters, and `heal` (herdr resumes panes with a bare
# `<agent> --resume <id>`, losing all flags — heal relaunches them with the saved ones).
# Backend contract: see lib/backend-tmux.sh.

_H() { local h; h=$(resolve_herdr) || die "herdr not found (set herdr_bin in $CONFIG_FILE)"; "$h" "$@"; }
_hh() { local h; h=$(resolve_herdr) || die "herdr not found"; HERDR_BIN="$h" AS_REGISTRY="$REGISTRY" AS_AGENT="${OPT_agent:-}" python3 "$SCRIPT_ROOT/lib/herdr_helper.py" "$@"; }
_jget() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
_json_args() { python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$@"; }

herdr_spawn() {
    local abs_path="$1" title="$2" show_url="$3" start_prompt="$4"
    local kind; kind=$(ag kind)

    local base_name name final="$title" i=2
    base_name=$(_hh slug "$title"); name="$base_name"
    while _hh taken "$name"; do name="${base_name:0:29}-$i"; final="${title}-${i}"; ((i++)); done
    local label="$final"
    [[ -n "$CFG_rc_prefix" && "$final" == "$CFG_rc_prefix"* ]] && label="${final#"$CFG_rc_prefix"}"

    local ws_json ws pane
    ws_json=$(_H workspace create --cwd "$abs_path" --label "$label" --no-focus) || die "herdr workspace create failed"
    ws=$(printf '%s' "$ws_json" | _jget 'd["result"]["workspace"]["workspace_id"]')
    pane=$(printf '%s' "$ws_json" | _jget 'd["result"]["root_pane"]["pane_id"]')
    sleep 1   # let the pane's shell reach its prompt

    ag args "$final"
    local target="$pane" out rc=0
    if [[ -n "$kind" ]]; then
        [[ -n "$(agcfg bin)" ]] && echo "note: herdr starts its canonical '$kind' from the pane PATH — [agents.$AGENT] bin is not used here" >&2
        out=$(_H agent start "$name" --kind "$kind" --pane "$pane" --timeout 60000 -- "${AGENT_ARGS[@]}" 2>&1) || rc=$?
        if (( rc != 0 )); then
            if printf '%s' "$out" | grep -q agent_not_ready; then
                echo "$PROG: $AGENT started but is BLOCKED on a startup dialog in $pane:" >&2
                _H agent read "$name" --source visible --lines 25 >&2 || true
                echo "answer it: herdr agent send-keys $name <keys>   (or close: $PROG kill $name)" >&2
            else
                echo "$PROG: herdr agent start failed: $out" >&2
                echo "is '$kind' on the interactive PATH of a herdr pane?" >&2
                _H workspace close "$ws" >/dev/null 2>&1 || true
            fi
            exit 1
        fi
        target="$name"
    else
        _H pane run "$pane" "$(printf '%q ' "$AGENT_BIN" "${AGENT_ARGS[@]}")" >/dev/null || die "herdr pane run failed"
        local re; re=$(ag ready_re)
        if [[ -n "$re" ]]; then _H pane wait-output "$pane" --regex "$re" --timeout 40000 >/dev/null 2>&1 \
            || echo "note: ready pattern not seen in 40s — check: herdr pane read $pane" >&2
        else sleep 3; fi
        name=""
    fi

    # registry: what we launched, so `heal` can restore it (OPT_resume excluded on purpose)
    local saved_resume="$OPT_resume"; OPT_resume=""; ag args "$final"; local args_json; args_json=$(_json_args "${AGENT_ARGS[@]}"); OPT_resume="$saved_resume"
    _hh reg-put "${name:-$pane}" "$(python3 -c 'import json,sys
a=sys.argv
print(json.dumps({"agent":a[1],"title":a[2],"cwd":a[3],"workspace":a[4],"pane":a[5],
  "params":{"permission_mode":a[6],"model":a[7],"effort":a[8]},"args":json.loads(a[9])}, ensure_ascii=False))' \
        "$AGENT" "$final" "$abs_path" "$ws" "$pane" "$(ageff permission_mode)" "$(ageff model)" "$(ageff effort)" "$args_json")"

    local rc_active=0 url="" screen iters
    if ag has_rc; then
        iters=$(awk -v t="$URL_TIMEOUT_S" -v s="$POLL_INTERVAL_S" 'BEGIN{print int(t/s)}')
        for _ in $(seq 1 "$iters"); do
            (( rc_active )) || { _hh bridge "$pane" && rc_active=1; }
            if [[ -z "$url" ]]; then
                screen=$(_H agent read "$target" --source recent-unwrapped --lines 60 2>/dev/null || true)
                url=$(printf '%s' "$screen" | grep -oE "$URL_RE" | tail -1 || true)
            fi
            if (( rc_active )) && { (( !show_url )) || [[ -n "$url" ]]; }; then break; fi
            sleep "$POLL_INTERVAL_S"
        done
    fi

    local bre screen0; bre=$(ag blocked_re)
    if [[ -n "$bre" ]]; then
        sleep 1; screen0=$(_H pane read "$pane" --source visible --lines 40 2>/dev/null || true)
        if printf '%s' "$screen0" | grep -qE "$bre"; then
            echo "$PROG: $AGENT is waiting on a startup dialog in $pane — the seed prompt was NOT sent:" >&2
            printf '%s\n' "$screen0" | grep -v '^[[:space:]]*$' | tail -15 >&2
            echo "answer it (herdr agent send-keys ${name:-$pane} <keys>), then: $PROG send ${name:-$pane} \"…\"" >&2
            exit 1
        fi
    fi

    local prompt_sent=0
    if [[ -n "$start_prompt" ]]; then
        if [[ -n "$kind" ]]; then _H agent prompt "$target" "$start_prompt" >/dev/null && prompt_sent=1
        else _H pane send-text "$pane" "$start_prompt" >/dev/null && _H pane send-keys "$pane" enter >/dev/null && prompt_sent=1; fi
    fi

    printf 'SESSION: %s\n' "$final"
    printf 'AGENT:   %s\n' "$AGENT"
    printf 'BACKEND: herdr (%s, pane %s, workspace %s)\n' "${name:+agent $name}" "$pane" "$ws"
    print_status "$rc_active" "$show_url" "$url" "$target" "check: herdr agent read $target"
    if [[ -n "$name" ]]; then printf 'ATTACH:  herdr agent attach %s\n' "$name"; else printf 'ATTACH:  herdr (workspace %s)\n' "$ws"; fi
    (( prompt_sent )) && printf 'PROMPT:  sent (%d chars)\n' "${#start_prompt}"
    if ag has_rc && (( !rc_active )); then exit 1; fi
}

herdr_ls() { _hh ls; }

herdr_resolve() {
    local out rc=0
    out=$(_hh resolve "$1") || rc=$?
    (( rc == 0 )) || { printf '%s\n' "$out"; return "$rc"; }
    printf '%s\n' "${out%%$'\t'*}"
}

herdr_whoami() { _hh whoami; }

herdr_send() {
    local target="$1" text="$2" from="${3:-}" out rc=0 info name
    info=$(_hh pane-of "$target") || die "send: '$target' is gone"
    IFS=$'\t' read -r _ _ name _ <<< "$info"
    if [[ -n "$name" ]]; then
        out=$(_H agent prompt "$target" "$text" 2>&1) || rc=$?
        if (( rc != 0 )); then
            printf '%s' "$out" | grep -q agent_blocked && die "send: '$target' is waiting on a dialog — look first: herdr agent read $target"
            die "send: herdr agent prompt failed: $out"
        fi
    else
        _H pane send-text "$target" "$text" >/dev/null && _H pane send-keys "$target" enter >/dev/null || die "send: herdr pane send failed"
    fi
    echo "sent to $target (${#text} chars${from:+, from $from})"
}

herdr_kill() {
    local target="$1" info pane ws name pids n
    info=$(_hh pane-of "$target") || die "kill: no live herdr session '$target'"
    IFS=$'\t' read -r pane ws name _ <<< "$info"
    pids=$(_hh pids "$pane"); pids="$pids $(_tree_pids $pids)"
    n=$(_hh ws-panes "$ws")
    if [[ "$n" == 1 ]]; then _H workspace close "$ws" >/dev/null; else _H pane close "$pane" >/dev/null; fi
    _hh reg-del "${name:-$pane}"
    [[ -n "${pids// /}" ]] && { sleep 1; _kill_pids $pids; }
    echo "killed: ${name:-$pane}"
}

herdr_kill_all() {
    # Only sessions WE spawned (registry) — never other tools' herdr agents.
    local k any=0
    while IFS= read -r k; do
        [[ -n "$k" ]] || continue
        if _hh pane-of "$k" >/dev/null; then herdr_kill "$k"; any=1; else _hh reg-del "$k"; fi
    done < <(_hh reg-keys)
    (( any )) || echo "(no agent-sessions herdr sessions running)"
}

herdr_refresh() {
    local target="$1" info agent old url="" cand iters
    info=$(_hh pane-of "$target") || die "refresh: '$target' is gone"
    IFS=$'\t' read -r _ _ _ agent <<< "$info"
    [[ "$agent" == claude ]] || die "refresh: only Claude sessions have Remote Control"
    old=$(_H agent read "$target" --source recent-unwrapped --lines 200 2>/dev/null | grep -oE "$URL_RE" | tail -1 || true)
    _H agent prompt "$target" "/remote-control" >/dev/null || die "refresh: cannot prompt $target"
    iters=$(awk -v t="$URL_TIMEOUT_S" -v s="$POLL_INTERVAL_S" 'BEGIN{print int(t/s)}')
    for _ in $(seq 1 "$iters"); do
        cand=$(_H agent read "$target" --source recent-unwrapped --lines 200 2>/dev/null | grep -oE "$URL_RE" | tail -1 || true)
        [[ -n "$cand" && "$cand" != "$old" ]] && { url="$cand"; break; }
        sleep "$POLL_INTERVAL_S"
    done
    printf 'SESSION: %s\n' "$target"
    if [[ -n "$url" ]]; then printf 'URL:     %s\n' "$url"
    else printf 'URL:     <no new URL within %ss — old still: %s>\n' "$URL_TIMEOUT_S" "${old:-none}"; fi
    [[ -n "$url" ]] || exit 1
}

herdr_self_close() {
    local pane="${HERDR_PANE_ID:?}" info ws name
    info=$(_hh pane-of "$pane") || info="$pane	${HERDR_WORKSPACE_ID:-}		"
    IFS=$'\t' read -r pane ws name _ <<< "$info"
    _hh reg-del "${name:-$pane}"
    echo "self-close: closing herdr ${ws:+workspace $ws / }pane $pane …"
    if [[ -n "$ws" && "$(_hh ws-panes "$ws")" == 1 ]]; then _H workspace close "$ws" >/dev/null
    else _H pane close "$pane" >/dev/null; fi
}

# heal — after a herdr restart herdr resumes each agent pane bare (`claude --resume <uuid>`, …):
# Claude's RC gets a DERIVED name, permission mode / model reset. For every registry session in
# that state AND idle: quit the agent, relaunch it with the saved parameters + resume.
herdr_heal() {
    local dry=0; [[ "${1:-}" == "--dry-run" ]] && dry=1
    local plan; plan=$(_hh heal-plan)
    [[ -z "$plan" ]] && { echo "heal: every agent-sessions herdr session runs with its launch flags — nothing to do"; return 0; }
    local name pane uuid status agent mode ent title kind
    while IFS=$'\t' read -r name pane uuid status agent mode; do
        [[ -n "$name" ]] || continue
        ent=$(_hh reg-get "$name"); title=$(printf '%s' "$ent" | _jget 'd["title"]')
        if [[ "$status" != idle && "$status" != done ]]; then echo "heal: skip $name ($title) — '$status', not idle; retry later"; continue; fi
        [[ -n "$uuid" ]] || { echo "heal: skip $name — herdr has no session id for it (herdr integration install $agent?)"; continue; }
        if (( dry )); then echo "heal: would relaunch $name ($agent, $title) resuming $uuid"; continue; fi
        AGENT="$agent"; kind=$(ag kind)
        [[ -n "$kind" ]] || { echo "heal: skip $name — '$agent' isn't a herdr-recognised agent"; continue; }
        echo "heal: relaunching $name ($agent, $title) …"
        _hh reg-patch "$name" "{\"uuid\": \"$uuid\"}"     # remember it: the agent name dies with the process
        if [[ "$mode" == running ]]; then
            _H agent prompt "$name" "$(ag exit_cmd)" >/dev/null 2>&1 || true
            local gone=0
            for _ in $(seq 1 60); do [[ -z "$(_hh pids "$pane")" ]] && { gone=1; break; }; sleep 0.5; done
            (( gone )) || { echo "heal: $name did not exit within 30s — left as is" >&2; continue; }
        fi
        sleep 1
        OPT_permission_mode=$(printf '%s' "$ent" | _jget 'd["params"]["permission_mode"]')
        OPT_model=$(printf '%s' "$ent" | _jget 'd["params"]["model"]')
        OPT_effort=$(printf '%s' "$ent" | _jget 'd["params"]["effort"]')
        OPT_resume="$uuid"
        ag args "$title"
        if _H agent start "$name" --kind "$kind" --pane "$pane" --timeout 60000 -- "${AGENT_ARGS[@]}" >/dev/null 2>&1; then
            echo "heal: $name back with its flags ($title)"
        else
            echo "heal: $name relaunch did not report ready — check: herdr agent read $pane" >&2
        fi
        OPT_permission_mode="" OPT_model="" OPT_effort="" OPT_resume=""
    done <<< "$plan"
}
