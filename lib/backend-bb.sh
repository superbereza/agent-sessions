# shellcheck shell=bash
# bb (getbb.app) backend for agent-sessions — sourced by bin/agent-sessions.
# A session = a bb thread (thr_…) in a bb project, driven through the `bb` CLI.
# Unlike herdr/tmux a bb thread is NOT a PTY this process runs in: it lives in
# bb's own server + UI (tailnet :3443) and bb persists/resumes it itself.
#
# Backend contract (see top of lib/backend-tmux.sh). bb specifics:
#   - no Remote Control: _refresh prints the bb thread URL, not an RC chat.
#   - _self_close / _whoami are unsupported (we are not inside the thread).
#   - adopt (OPT_resume): repoint the fresh thread's identity to an existing
#     Claude uuid by a LIVE edit of bb.db `events` — bb re-reads it next turn,
#     no restart. (see backend-bb design doc.)

BB_DB="${BB_DB:-$HOME/.bb/bb.db}"

# bb CLI present and the server listening?  rc0 = usable.
_bb_cli_ok() {
    command -v bb >/dev/null 2>&1 || return 1
    ss -tlnH 2>/dev/null | grep -q ':38886' || return 1
}

# $AGENT → bb provider id.  rc1 + stderr for an agent bb can't run.
bb_provider_of() {
    case "$AGENT" in
        claude) echo claude-code ;;
        codex)  echo codex ;;
        *) echo "bb backend supports claude|codex only (got '$AGENT')" >&2; return 1 ;;
    esac
}

# --- registry (shared herdr-sessions.json; bb entries carry backend:"bb") --
_bb_hh() { AS_REGISTRY="$REGISTRY" python3 "$SCRIPT_ROOT/lib/herdr_helper.py" "$@"; }
_bb_reg_put() {   # TITLE CWD THREAD_ID PROJECT_ID PROVIDER UUID
    _bb_hh reg-put "$1" "$(python3 -I -c 'import json,sys
a=sys.argv
print(json.dumps({"agent":a[1],"backend":"bb","title":a[2],"cwd":a[3],
  "thread_id":a[4],"project_id":a[5],"provider":a[6],"uuid":a[7]}, ensure_ascii=False))' \
      "$AGENT" "$1" "$2" "$3" "$4" "$5" "$6")"
}

# ABS_PATH -> existing project id whose path matches, else create one.
_bb_find_or_create_project() {
    local path="$1" pid
    pid=$(bb project list --json 2>/dev/null | python3 -I -c 'import json,sys
want=sys.argv[1]
try: d=json.load(sys.stdin)
except Exception: d=[]
items=d if isinstance(d,list) else d.get("projects",d.get("items",[]))
print(next((p.get("id") for p in items if p.get("path")==want),""))' "$path")
    [[ -z "$pid" ]] && pid=$(bb project create --name "$(basename "$path")" --root "$path" --json 2>/dev/null | python3 -I -c 'import json,sys
try: print(json.load(sys.stdin).get("id",""))
except Exception: print("")')
    [[ -n "$pid" ]] && printf '%s\n' "$pid"
}

# --- contract -------------------------------------------------------------
_bb_todo() { echo "bb backend: '${1:-this}' not yet implemented" >&2; return 1; }
bb_spawn() {   # ABS_PATH TITLE SHOW_URL PROMPT  (reads AGENT, OPT_resume, OPT_model)
    local abs="$1" title="$2" show_url="$3" prompt="$4"
    _bb_cli_ok || die "bb server not reachable (:38886) — is bb-app running?"
    local prov; prov=$(bb_provider_of) || die "bb backend supports claude|codex only (got '$AGENT')"
    local pid; pid=$(_bb_find_or_create_project "$abs")
    [[ -n "$pid" ]] || die "bb: could not find or create a project for $abs"
    local -a extra=(); [[ -n "${OPT_model:-}" ]] && extra+=(--model "$OPT_model")
    local out tid
    out=$(bb thread spawn --project "$pid" --environment "$abs" --provider "$prov" \
            --title "$title" --prompt "$prompt" --permission-mode auto "${extra[@]}" --json 2>&1) \
        || die "bb thread spawn failed: $out"
    tid=$(printf '%s' "$out" | python3 -I -c 'import json,sys
try: print(json.load(sys.stdin).get("id",""))
except Exception: print("")')
    [[ -n "$tid" ]] || die "bb: no thread id from spawn — $out"
    _bb_reg_put "$title" "$abs" "$tid" "$pid" "$prov" ""
    printf 'SESSION:  %s   (bb thread %s)\n' "$title" "$tid"
    (( show_url )) && bb_refresh "$tid"
    return 0
}
bb_ls() {   # our bb threads (registry backend:bb) joined with live status
    python3 -I - "$REGISTRY" <<'PY'
import json,os,subprocess,sys
reg=json.load(open(sys.argv[1])) if os.path.exists(sys.argv[1]) else {}
ours=[(k,v) for k,v in reg.items() if v.get("backend")=="bb"]
if not ours: sys.exit(0)
st={}
try:
    out=subprocess.run(["bb","thread","list","--json"],capture_output=True,text=True,timeout=15).stdout
    d=json.loads(out); items=d if isinstance(d,list) else d.get("threads",d.get("items",[]))
    st={t.get("id"):t.get("status") for t in items}
except Exception: pass
for k,v in ours:
    tid=v.get("thread_id","")
    print(f"  {k}  [{v.get('agent','')}]  {st.get(tid,'?')}  {tid}")
PY
}
bb_resolve() {   # QUERY -> thread_id ; rc1 none, rc2 ambiguous
    python3 -I - "$REGISTRY" "$1" <<'PY'
import json,os,sys
reg=json.load(open(sys.argv[1])) if os.path.exists(sys.argv[1]) else {}
q=sys.argv[2]; hits=[]
for k,v in reg.items():
    if v.get("backend")!="bb": continue
    tid=v.get("thread_id","")
    if q==tid or q==k or q==v.get("title","") or (q and q in k):
        if tid: hits.append(tid)
hits=list(dict.fromkeys(hits))
if not hits: sys.exit(1)
if len(hits)>1: sys.exit(2)
print(hits[0])
PY
}
bb_send() {   # ID TEXT FROM  (FROM unused: bb threads are single-agent)
    local id="$1" text="$2"
    bb thread tell "$id" "$text" --mode queue >/dev/null 2>&1 \
        || bb thread tell "$id" "$text" --mode queue
}
bb_kill() {   # ID (thread_id) — soft: release runtime, archive, deregister
    local id="$1"
    bb thread stop "$id" >/dev/null 2>&1
    bb thread archive "$id" >/dev/null 2>&1
    _bb_hh reg-del "$id"
}
bb_kill_all() {
    local tids t
    tids=$(python3 -I - "$REGISTRY" <<'PY'
import json,os,sys
reg=json.load(open(sys.argv[1])) if os.path.exists(sys.argv[1]) else {}
for k,v in reg.items():
    if v.get("backend")=="bb" and v.get("thread_id"): print(v["thread_id"])
PY
)
    for t in $tids; do bb_kill "$t"; done
}
bb_refresh()    { _bb_todo refresh; }
bb_self_close() { echo "self-close is not supported on the bb backend (a bb thread is not a PTY this process runs in)" >&2; return 1; }
bb_whoami()     { echo "whoami is not supported on the bb backend" >&2; return 1; }
