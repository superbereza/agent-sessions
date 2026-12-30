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
# NB: capture ss output and string-match instead of `ss | grep -q`, which
# under `set -o pipefail` races — grep -q closes the pipe, ss gets SIGPIPE,
# and the pipeline returns non-zero, flapping bb "unavailable" under load.
_bb_cli_ok() {
    command -v bb >/dev/null 2>&1 || return 1
    local socks; socks=$(ss -tlnH 2>/dev/null) || true
    [[ "$socks" == *:38886* ]]
}

# $AGENT → bb provider id.  rc1 + stderr for an agent bb can't run.
bb_provider_of() {
    case "$AGENT" in
        claude) echo claude-code ;;
        codex)  echo codex ;;
        *) echo "bb backend supports claude|codex only (got '$AGENT')" >&2; return 1 ;;
    esac
}

# agent-sessions permission mode → bb's (accept-edits | auto | full).  rc1 + stderr
# for a mode bb has no equivalent of: never run with looser rights than asked.
bb_permission_of() {   # MODE
    case "$1" in
        ""|none|auto) echo auto ;;
        bypass|bypassPermissions|dangerously-skip-permissions|yolo|dangerously-bypass|full) echo full ;;
        acceptEdits|accept-edits) echo accept-edits ;;
        *) echo "bb has no permission mode '$1' (bypass | auto | acceptEdits)" >&2; return 1 ;;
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

# ABS_PATH -> project id. Resolution order:
#   1. --project <id|name> override (OPT_project) — exact; use it for repos with
#      NO git remote, where grouping-by-remote can't apply.
#   2. an existing project whose gitRemoteUrl == ABS_PATH's origin remote
#      → every worktree of one repo lands in ONE project (no project-per-cwd).
#   3. an existing project whose default-source path == ABS_PATH (legacy exact).
#   4. create one (named after --project or basename, rooted at ABS_PATH).
# NB: bb's JSON carries the path in sources[].path (top-level "path" is null) and
# the remote as "gitRemoteUrl" — matching the wrong keys silently creates dupes.
_bb_find_or_create_project() {
    local path="$1" pid remote listing
    listing=$(bb project list --json 2>/dev/null)
    remote=$(git -C "$path" config --get remote.origin.url 2>/dev/null)
    pid=$(printf '%s' "$listing" | OPT_project="${OPT_project:-}" python3 -I -c '
import json,sys,os
want_path=sys.argv[1]; want_remote=sys.argv[2]; override=os.environ.get("OPT_project","")
try: d=json.load(sys.stdin)
except Exception: d=[]
items=d if isinstance(d,list) else d.get("projects",d.get("items",[]))
def norm(u):
    u=(u or "").strip()
    return (u[:-4] if u.endswith(".git") else u).rstrip("/")
def dpath(p):
    ss=p.get("sources") or []
    for s in ss:
        if s.get("isDefault"): return s.get("path")
    return (ss[0].get("path") if ss else p.get("path"))
pid=""
if override:
    pid=next((p["id"] for p in items if p.get("id")==override or p.get("name")==override),"")
if not pid and want_remote:
    nr=norm(want_remote)
    pid=next((p["id"] for p in items if nr and norm(p.get("gitRemoteUrl"))==nr),"")
if not pid:
    pid=next((p["id"] for p in items if dpath(p)==want_path),"")
print(pid)' "$path" "$remote")
    if [[ -z "$pid" ]]; then
        local name="${OPT_project:-$(basename "$path")}"
        pid=$(bb project create --name "$name" --root "$path" --json 2>/dev/null | python3 -I -c 'import json,sys
try: print(json.load(sys.stdin).get("id",""))
except Exception: print("")')
    fi
    [[ -n "$pid" ]] && printf '%s\n' "$pid"
}

# Repoint an idle bb thread's identity to an existing Claude uuid by a LIVE
# edit of bb.db `events` (provider_thread_id col + data.providerThreadId).
# bb re-derives the id at the next turn — no restart. Echoes the old uuid.
_bb_repoint_identity() {   # THREAD_ID NEW_UUID
    python3 -I - "$BB_DB" "$1" "$2" <<'PY'
import sqlite3,sys
db,tid,new=sys.argv[1],sys.argv[2],sys.argv[3]
c=sqlite3.connect(db,timeout=5); c.execute("pragma busy_timeout=5000")
row=c.execute("select provider_thread_id from events where thread_id=? and type='thread/identity' order by sequence desc limit 1",(tid,)).fetchone()
cur=row[0] if row else None
if not cur: sys.stderr.write("no identity event\n"); sys.exit(1)
c.execute("update events set provider_thread_id=case when provider_thread_id=? then ? else provider_thread_id end, data=replace(data,?,?) where thread_id=?",(cur,new,cur,new,tid))
c.commit()
left=c.execute("select count(*) from events where thread_id=? and provider_thread_id=?",(tid,cur)).fetchone()[0]
if left: sys.stderr.write("repoint incomplete\n"); sys.exit(1)
print(cur)
PY
}

# An existing bb thread that already owns UUID, as "thread_id<TAB>project_id"
# (prefer an archived one). Lets a round-trip move REUSE that thread — unarchive
# it, and it resumes on its own — instead of injecting a duplicate (which bb
# rejects with "provider session belongs to another thread", HTTP 409). Empty
# when no bb thread owns the uuid yet (a genuine first-time adopt).
_bb_owner_of_uuid() {   # UUID
    python3 -I - "$BB_DB" "$1" <<'PY'
import sqlite3,sys
c=sqlite3.connect(f"file:{sys.argv[1]}?mode=ro",uri=True)
rows=c.execute("""select distinct t.id,t.project_id,t.archived_at
  from threads t join events e on e.thread_id=t.id
  where e.provider_thread_id=? and t.deleted_at is null""",(sys.argv[2],)).fetchall()
if not rows: raise SystemExit(0)
rows.sort(key=lambda r:(0 if r[2] else 1))  # prefer an archived owner
print("%s\t%s"%(rows[0][0],rows[0][1] or ""))
PY
}

# TID -> the thread's current provider_thread_id (Claude session uuid).
# Polls briefly for the identity event so a fresh spawn is movable right away.
_bb_identity_of() {
    python3 -I - "$BB_DB" "$1" <<'PY'
import sqlite3,sys,time
db,tid=sys.argv[1],sys.argv[2]
for _ in range(12):
    c=sqlite3.connect(db)
    r=c.execute("select provider_thread_id from events where thread_id=? and type='thread/identity' order by sequence desc limit 1",(tid,)).fetchone()
    c.close()
    if r and r[0]: print(r[0]); break
    time.sleep(0.5)
PY
}

# --- contract -------------------------------------------------------------
bb_spawn() {   # ABS_PATH TITLE SHOW_URL PROMPT  (reads AGENT, OPT_resume, OPT_model, OPT_effort, OPT_permission_mode)
    local abs="$1" title="$2" show_url="$3" prompt="$4"
    _bb_cli_ok || die "bb server not reachable (:38886) — is bb-app running?"
    local prov; prov=$(bb_provider_of) || die "bb backend supports claude|codex only (got '$AGENT')"
    # The mode comes from the flag (or a moved session) only, NOT from the settings:
    # their built-in default is "bypass", which would give every bb thread full rights.
    local perm; perm=$(bb_permission_of "${OPT_permission_mode:-}") || exit 1

    # Round-trip adopt: if a bb thread already owns this Claude session (e.g. an
    # archived shell from an earlier move OUT of bb), REUSE it — unarchive and it
    # resumes on its own. No new thread, no identity injection, no 409 conflict.
    if [[ -n "${OPT_resume:-}" ]]; then
        local oinfo otid opid
        oinfo=$(_bb_owner_of_uuid "$OPT_resume") || true
        if [[ -n "$oinfo" ]]; then
            IFS=$'\t' read -r otid opid <<< "$oinfo"
            bb thread unarchive "$otid" >/dev/null 2>&1
            _bb_reg_put "$title" "$abs" "$otid" "$opid" "$prov" "$OPT_resume"
            # The thread has its own model/effort/mode: change only what was asked for.
            local -a upd=() tell=()
            [[ -n "${OPT_model:-}" ]]  && upd+=(--model "$OPT_model")
            [[ -n "${OPT_effort:-}" ]] && upd+=(--reasoning-level "$OPT_effort")
            if (( ${#upd[@]} )); then
                bb thread update "$otid" "${upd[@]}" >/dev/null || echo "warning: bb did not accept ${upd[*]} for $otid — it keeps its previous settings" >&2
            fi
            if [[ -n "${OPT_permission_mode:-}" ]]; then
                # bb takes a new mode only together with a message
                if [[ -n "$prompt" ]]; then tell+=(--permission-mode "$perm")
                else echo "warning: $otid keeps its own permission mode — bb changes it only with a message (--prompt)" >&2; fi
            fi
            [[ -n "$prompt" ]] && bb thread tell "$otid" "$prompt" --mode queue "${tell[@]}" >/dev/null 2>&1
            printf 'SESSION:  %s   (bb thread %s)  reused (unarchived)\n' "$title" "$otid"
            (( show_url )) && bb_refresh "$otid"
            return 0
        fi
    fi

    local pid; pid=$(_bb_find_or_create_project "$abs")
    [[ -n "$pid" ]] || die "bb: could not find or create a project for $abs"
    local model effort; model=$(ageff model); effort=$(ageff effort)
    local -a extra=(--permission-mode "$perm")
    [[ -n "$model" ]]  && extra+=(--model "$model")
    [[ -n "$effort" ]] && extra+=(--reasoning-level "$effort")
    # first-time adopt: bb thread spawn always runs its first prompt, so it runs
    # on a throwaway fresh session; the user's real prompt is delivered to the
    # adopted (resumed) session after the identity is repointed.
    local spawn_prompt="$prompt" deferred=""
    if [[ -n "${OPT_resume:-}" ]]; then spawn_prompt="(adopting an existing session — initializing)"; deferred="$prompt"; fi
    local out tid
    out=$(bb thread spawn --project "$pid" --environment "$abs" --provider "$prov" \
            --title "$title" --prompt "$spawn_prompt" "${extra[@]}" --json 2>&1) \
        || die "bb thread spawn failed: $out"
    tid=$(printf '%s' "$out" | python3 -I -c 'import json,sys
try: print(json.load(sys.stdin).get("id",""))
except Exception: print("")')
    [[ -n "$tid" ]] || die "bb: no thread id from spawn — $out"
    local uuid=""
    if [[ -n "${OPT_resume:-}" ]]; then
        uuid="$OPT_resume"
        bb thread wait "$tid" --status idle >/dev/null 2>&1
        if [[ "$prov" == claude ]]; then
            local enc jf
            enc=$(printf '%s' "$abs" | sed 's#[/.]#-#g')
            jf="$HOME/.claude/projects/$enc/$uuid.jsonl"
            [[ -f "$jf" ]] || echo "adopt: no transcript for $uuid under $abs — bb will start it fresh" >&2
        fi
        # codex-into-bb resume WORKS (verified 2026-12-02): bb's codex provider keys
        # off provider_thread_id, which IS the codex session id, so repointing it
        # resumes the ~/.codex rollout in place — same mechanism as claude's uuid.
        _bb_repoint_identity "$tid" "$uuid" >/dev/null || die "bb adopt: failed to repoint $tid -> $uuid"
        bb thread stop "$tid" >/dev/null 2>&1   # release the warm runtime → next turn re-reads events (resumes uuid)
        [[ -n "$deferred" ]] && bb thread tell "$tid" "$deferred" --mode queue >/dev/null 2>&1
    else
        uuid=$(_bb_identity_of "$tid")   # capture bb's fresh session id so the session is movable
    fi
    _bb_reg_put "$title" "$abs" "$tid" "$pid" "$prov" "$uuid"
    local note=""; [[ -n "${OPT_resume:-}" ]] && note="  adopted $uuid"
    printf 'SESSION:  %s   (bb thread %s)%s\n' "$title" "$tid" "$note"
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
    _bb_cli_ok || die "bb server not reachable (:38886) — is bb-app running?"
    bb thread tell "$id" "$text" --mode queue >/dev/null 2>&1 \
        || bb thread tell "$id" "$text" --mode queue
}
bb_kill() {   # ID (thread_id) — soft: release runtime, archive, then deregister
    local id="$1"
    # Deregister ONLY after bb actually archived the thread, so the registry
    # never claims a session is gone while it still lingers in bb.
    _bb_cli_ok || die "bb server not reachable (:38886) — can't close bb thread $id; retry when bb-app is up"
    bb thread stop "$id" >/dev/null 2>&1
    bb thread archive "$id" >/dev/null 2>&1 \
        || die "bb: failed to archive thread $id — left tracked (check: bb thread show $id)"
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
bb_refresh() {   # ID — bb has no Remote Control; print the thread's bb UI URL
    local id="$1" base
    base="${BB_APP_URL:-$(systemctl --user show bb-app.service -p Environment --value 2>/dev/null | tr ' ' '\n' | sed -n 's/^BB_APP_URL=//p')}"
    [[ -n "$base" ]] || base="http://127.0.0.1:38886"
    printf 'URL:      %s   (bb thread %s — open in the bb UI)\n' "$base" "$id"
}
bb_rename() {   # TID NEW_TITLE — rename the bb thread + rekey the registry (key = full title)
    local tid="$1" title="$2" old_key
    old_key=$(python3 -I - "$REGISTRY" "$tid" <<'PY'
import json,os,sys
reg=json.load(open(sys.argv[1])) if os.path.exists(sys.argv[1]) else {}
tid=sys.argv[2]
for k,v in reg.items():
    if v.get("backend")=="bb" and v.get("thread_id")==tid: print(k); break
PY
)
    [[ -n "$old_key" ]] || die "rename: bb thread $tid is not in the registry"
    bb thread update "$tid" --title "$title" >/dev/null 2>&1 \
        || die "rename: 'bb thread update' failed (is bb running?)"
    _reg_rekey "$old_key" "$title" "$title" || die "rename: registry rekey failed"
}

# Registry entry for a thread_id -> "title\tcwd\tproject_id\tprovider" (bb only).
_bb_reg_by_tid() {
    python3 -I - "$REGISTRY" "$1" <<'PY'
import json,os,sys
reg=json.load(open(sys.argv[1])) if os.path.exists(sys.argv[1]) else {}
tid=sys.argv[2]
for k,v in reg.items():
    if v.get("backend")=="bb" and v.get("thread_id")==tid:
        print("\t".join([v.get("title",k),v.get("cwd",""),v.get("project_id",""),v.get("provider","")]))
        break
PY
}

# Prints the title if a registry key by that name already exists (else nothing).
_bb_reg_has() {
    python3 -I - "$REGISTRY" "$1" <<'PY'
import json,os,sys
reg=json.load(open(sys.argv[1])) if os.path.exists(sys.argv[1]) else {}
if sys.argv[2] in reg: print(sys.argv[2])
PY
}

# bb_branch SRC TITLE WORKTREE BASE SEED SEEDFILE PROMPT PROMPTFILE AT
# Fork a bb thread (carries its full history) into a NEW registered session. The
# source is untouched and keeps running. Worktree branches get a fresh git
# worktree environment; otherwise the fork reuses the source's cwd.
bb_branch() {
    local src="$1" title="$2" worktree="$3" base="$4" seed="$5" seedfile="$6" prompt="$7" promptfile="$8" at="$9"
    _bb_cli_ok || die "branch needs the bb backend (bb server on :38886) — is bb-app running?"

    # Source metadata: prefer our registry; fall back to `bb thread show`.
    local stitle scwd spid sprov
    IFS=$'\t' read -r stitle scwd spid sprov <<< "$(_bb_reg_by_tid "$src")"
    if [[ -z "$scwd" || -z "$sprov" ]]; then
        local shown; shown=$(bb thread show "$src" --json 2>/dev/null) \
            || die "branch: can't read source thread '$src'"
        IFS=$'\t' read -r stitle scwd spid sprov < <(printf '%s' "$shown" | python3 -I -c '
import json,sys
try:
    d=json.load(sys.stdin); t=d.get("thread",d); e=d.get("environment") or {}
    p=t.get("providerId","") or t.get("provider","")
    p="claude-code" if "claude" in p else ("codex" if "codex" in p else p)
    print("\t".join([t.get("title",""), e.get("path",""), t.get("projectId",""), p]))
except Exception:
    print("\t\t\t")') || true
    fi
    [[ -n "$sprov" ]] || sprov=claude-code

    # Clean title: given (prefixed) or derived "<source>-branch" (never bb's "(1) …").
    if [[ -n "$title" ]]; then title=$(make_title "$title" ""); else title=$(make_title "${stitle##*/}-branch" ""); fi
    # Keep the registry key unique: a deterministic derived title (or a repeated
    # explicit one) must not clobber an existing tracked session's entry.
    local base_title="$title" n=2
    while [[ -n "$(_bb_reg_has "$title")" ]]; do title="${base_title}-${n}"; n=$((n+1)); done

    local -a fa=(thread fork "$src" --title "$title" --json)
    if [[ -n "$worktree" ]]; then
        fa+=(--new-environment worktree)
        [[ -n "$base" ]] && fa+=(--base-branch "$base")
    else
        [[ -n "$scwd" ]] || die "branch: source cwd unknown — pass --worktree or check the source"
        fa+=(--environment "$scwd")
    fi
    [[ -n "$seed" ]]       && fa+=(--agent-context-seed "$seed")
    [[ -n "$seedfile" ]]   && fa+=(--agent-context-seed "$(cat "$seedfile")")
    [[ -n "$prompt" ]]     && fa+=(--prompt "$prompt")
    [[ -n "$promptfile" ]] && fa+=(--prompt-file "$promptfile")
    [[ -n "$at" ]]         && fa+=(--source-seq-end "$at")

    local out ntid npid ncwd
    # Capture stdout ONLY — folding stderr in (2>&1) would corrupt the JSON when a
    # successful fork also prints a progress/deprecation line. On failure bb's
    # error shows on the terminal and die fires.
    out=$(bb "${fa[@]}") || die "bb thread fork failed (bb printed the error above)"
    IFS=$'\t' read -r ntid npid ncwd < <(printf '%s' "$out" | python3 -I -c '
import json,sys
try:
    d=json.load(sys.stdin); t=d.get("thread",d); e=d.get("environment") or {}
    print("\t".join([t.get("id",""), t.get("projectId",""), e.get("path","")]))
except Exception:
    print("\t\t")') || true
    [[ -n "$ntid" ]] || die "bb: forked, but could not parse the new thread id from: $out"
    [[ -n "$ncwd" ]] || ncwd="$scwd"
    [[ -n "$npid" ]] || npid="$spid"

    # Register so the fork is a first-class session (not "мимо реестра"). uuid is
    # empty — a fresh fork has no Claude session id until its first turn. AGENT
    # (read by _bb_reg_put) is the source's, derived from its provider.
    local AGENT; case "$sprov" in codex) AGENT=codex ;; *) AGENT=claude ;; esac
    _bb_reg_put "$title" "$ncwd" "$ntid" "$npid" "$sprov" ""
    printf 'BRANCH:  %s   (bb thread %s)   forked from %s\n' "$title" "$ntid" "$src"
    [[ -n "$worktree" ]] && printf '  worktree: %s\n' "$ncwd"
    printf '  reach it:  %s send "%s" "…"   (or open it in the bb UI)\n' "$PROG" "$title"
}

bb_self_close() { echo "self-close is not supported on the bb backend (a bb thread is not a PTY this process runs in)" >&2; return 1; }
bb_whoami()     { echo "whoami is not supported on the bb backend" >&2; return 1; }
