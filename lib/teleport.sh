# lib/teleport.sh — `agent-sessions teleport`: move a Claude or Codex chat (Claude: plus its project memory)
# to another machine/cwd. This file holds cmd_teleport; jsonl transforms live in lib/teleport.py.
# Handles localhost (pure file-ops relocate) and remote (ssh/rsync landing + spawn --resume) targets, plus --dry-run.
# Agent (claude|codex) is auto-detected by which session store holds the id.

_TP_PY() { python3 "$SCRIPT_ROOT/lib/teleport.py" "$@"; }

# Live pid of a running `claude … <uuid>` process (empty if none).
_tp_live_pid() {
    local uuid="$1" p
    for p in /proc/[0-9]*; do
        [[ -r "$p/cmdline" ]] || continue
        if tr '\0' ' ' < "$p/cmdline" 2>/dev/null | grep -q -- "claude.*$uuid"; then
            echo "${p#/proc/}"; return 0
        fi
    done
    return 0
}

# Live /proc cwd of a running `claude … <uuid>` process, if any (empty otherwise).
_tp_live_cwd() {
    local pid; pid=$(_tp_live_pid "$1")
    [[ -n "$pid" ]] && readlink "/proc/$pid/cwd" 2>/dev/null
    return 0
}

# teleport exit-worktree <session|uuid> [--dry-run]: drive the LIVE session out of its git
# worktree via ExitWorktree. Backend-agnostic: injects through `agent-sessions send` (herdr/bb/tmux),
# verifies structurally via /proc/<pid>/cwd.
_tp_exit_worktree() {
    local q="" dry=0 a
    for a in "$@"; do
        case "$a" in --dry-run) dry=1 ;; -*) die "teleport exit-worktree: unknown flag '$a'" ;; *) q="$a" ;; esac
    done
    [[ -n "$q" ]] || die "usage: $PROG teleport exit-worktree <session|uuid> [--dry-run]"
    local uuid="$q"
    if ! [[ "$uuid" =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]]; then
        uuid=$(python3 -I - "$REGISTRY" "$q" <<'PY'
import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: d={}
e=d.get(sys.argv[2]) or {}
print(e.get("uuid","") if isinstance(e,dict) else "")
PY
)
        [[ -n "$uuid" ]] || die "teleport exit-worktree: '$q' is not a uuid and has no registered uuid"
    fi
    local pid; pid=$(_tp_live_pid "$uuid")
    [[ -n "$pid" ]] || die "teleport exit-worktree: no live session for $uuid (resume it first, then retry)"
    local cur; cur=$(readlink "/proc/$pid/cwd" 2>/dev/null || true)
    if [[ -z "$cur" ]] || ! _TP_PY is-worktree-cwd "$cur"; then
        echo "session $uuid is not in a worktree (cwd=${cur:-?}) - nothing to do"; return 0
    fi
    local msg="Call the ExitWorktree tool now to leave the current git worktree and return to the repo root. This is an intentional relocation requested via agent-sessions teleport. After it completes, run pwd and confirm the new working directory."
    local backend="unresolved"
    if resolve_any "$q" >/dev/null 2>&1; then backend="$R_BACKEND"
    elif resolve_any "$uuid" >/dev/null 2>&1; then backend="$R_BACKEND"; q="$uuid"; fi
    if (( dry )); then
        echo "would run: $PROG send --raw $q <ExitWorktree instruction>   (backend: $backend, pid $pid, cwd $cur)"
        return 0
    fi
    [[ "$backend" != unresolved ]] || die "teleport exit-worktree: live pid $pid found but no backend session matches '$q'"
    echo "-> asking $uuid ($backend, pid $pid) to ExitWorktree via '$PROG send'; verifying via /proc..."
    "$0" send --raw "$q" "$msg" || die "teleport exit-worktree: send failed"
    local i new
    for ((i=0; i<15; i++)); do
        sleep 2
        new=$(readlink "/proc/$pid/cwd" 2>/dev/null || true)
        if [[ -n "$new" && "$new" != */.claude/worktrees/* ]]; then
            echo "exited worktree -> $new"; return 0
        fi
    done
    die "teleport exit-worktree: still in a worktree after ~30s - check the session (it may be busy or asking for confirmation)"
}

# Remote codex helper: build the ssh command string that runs a python snippet on the TARGET
# (the local _tp_codex_has_id can't run there). ops: has <id> -> print rollouts holding <id>;
# swap <id> <tmpfinal> -> remove every rollout for <id>, then rename <tmpfinal>.tmp -> <tmpfinal>.
# Every argument goes through printf %q (injection-safe); ~ is expanded by python on the target.
_tp_cx_remote_cmd() {
    local op="$1" id="$2" fin="$3" py
    py='import os,sys
op,u,fin=sys.argv[1:4]
root=os.path.expanduser("~/.codex/sessions")
fin=os.path.expanduser(fin)
def hits():
    r=[]
    for d,_,fs in os.walk(root):
        for f in sorted(fs):
            if f.startswith("rollout-") and f.endswith("-"+u+".jsonl"):
                r.append(os.path.join(d,f))
    return r
if op=="has":
    print("\n".join(hits()))
else:
    if not os.path.isfile(fin+".tmp"): sys.exit(1)
    for q in hits():
        os.remove(q)
    os.rename(fin+".tmp",fin)'
    printf 'python3 -c %q %q %q %q' "$py" "$op" "$id" "$fin"
}

# Remote landing: probe -> mkdir -> rsync (jsonl [+ memory]) -> `agent-sessions spawn --resume` on the target.
# Runs inside cmd_teleport and reads its locals (dynamic scope): target to mode tgt_cwd src_jsonl src_dir
# uuid src_cwd note rc_on model effort name dry force projects.
_tp_remote() {
    local host="$target" hname="${target##*@}" tenc new_uuid="$uuid"
    local q; q=$(printf %q "$tgt_cwd")
    if (( ! dry )); then   # resolve symlinks ON THE TARGET before encoding (fallback: path as given)
        local rcwd; rcwd=$(ssh "$host" "cd $q 2>/dev/null && pwd -P || echo $q") && [[ "$rcwd" == /* ]] && tgt_cwd="$rcwd"
    fi
    tenc=$(_TP_PY encode-cwd "$tgt_cwd")
    [[ "$mode" == clone ]] && new_uuid=$(python3 -c 'import uuid;print(uuid.uuid4())')
    local rdir="~/.claude/projects/$tenc" rjsonl="~/.claude/projects/$tenc/$new_uuid.jsonl"
    local rname="$new_uuid.jsonl" cx_root='~/.codex/sessions'
    if [[ "$agent" == codex ]]; then
        local now; now=$(date +%Y/%m/%d/%Y-%m-%dT%H-%M-%S)   # one call: dir and filename agree
        rdir="$cx_root/${now%/*}"; rname="rollout-${now##*/}-$new_uuid.jsonl"; rjsonl="$rdir/$rname"
    fi
    local lname="${name:-$hname/$(basename "$tgt_cwd")}"
    local m="$model"
    [[ -n "$m" || "$agent" == codex ]] || m=$(_TP_PY detect-model "$src_jsonl")   # codex: own config unless --model
    local self=0; [[ "${CLAUDE_CODE_SESSION_ID:-${CLAUDE_SESSION_ID:-}}" == "$uuid" ]] && self=1
    local e="$effort"
    [[ -z "$e" ]] && (( self )) && e="${CLAUDE_EFFORT:-}"   # carry the live effort only when teleporting self
    local srcm; srcm=$(uname -n)
    local brief_remote="/tmp/teleport-brief-$new_uuid.md"
    local spawn="agent-sessions spawn $(printf '%q %q' "$tgt_cwd" "$lname") --backend $(printf '%q' "$to") --agent $agent --resume $new_uuid"
    [[ -n "$m" ]] && spawn+=" --model $(printf '%q' "$m")"
    [[ -n "$e" ]] && spawn+=" --effort $(printf '%q' "$e")"
    spawn+=" --prompt-file $brief_remote --url"
    local probe='for b in agent-sessions '"$agent"' python3; do p=$(command -v $b 2>/dev/null); for d in $HOME/.npm-global/bin $HOME/.local/bin /usr/local/bin $HOME/bin; do [ -z "$p" ] && [ -x "$d/$b" ] && p="$d/$b"; done; [ -n "$p" ] || echo "MISSING:$b"; done'
    local briefing
    briefing="Teleported chat. Source machine: $srcm (cwd $src_cwd). Mode: $mode (uuid $uuid -> $new_uuid). Target cwd: $tgt_cwd.
The source session lives on — commit and push anything you change so the two copies don't diverge.${note:+
Note from the sender: $note}
Project files are not shipped with the transcript; they stay on $srcm unless synced separately."
    local mem_local="none (source has no memory/)"
    [[ "$agent" == codex ]] && mem_local="none (codex has no per-project memory/)"
    [[ "$agent" != codex && -d "$src_dir/memory" ]] && mem_local="ship $src_dir/memory only if $host:$rdir/memory is absent"
    if (( ! rc_on )); then
        if [[ "$agent" == codex ]]; then warn "teleport: --no-remote-control: no-op for codex (no Remote Control bridge)"
        else warn "teleport: --no-remote-control: spawn has no such flag yet; the landed chat gets the configured RC behaviour"; fi
    fi
    local agent_line=""; [[ "$agent" == codex ]] && agent_line=1
    if (( dry )); then
        cat <<PLAN
teleport plan (dry-run, nothing shipped)${agent_line:+
  agent:       $agent}
  mode:        $mode
  source:      $src_jsonl  (cwd $src_cwd)
  target:      $host   (cwd $tgt_cwd)
  uuid:        $uuid -> $new_uuid
  resolve:     ssh $host 'cd $q && pwd -P'  (symlinks resolved on the target at run time; encoded dir uses the result)
  probe:       ssh $host '<check agent-sessions, $agent (known install paths), python3>'
  ssh $host 'mkdir -p $rdir'
  rsync -aP <staged $mode jsonl> $host:$rjsonl
  memory:      $mem_local
  briefing:    rsync <tmp> $host:$brief_remote
  land:        ssh $host "$spawn"
PLAN
        return 0
    fi
    local miss; miss=$(ssh "$host" "$probe" 2>&1) || die "teleport: ssh to $host failed: $miss"
    miss=$(grep '^MISSING:' <<<"$miss" | sed 's/MISSING://' | tr '\n' ' ') || true   # grep rc 1 (nothing missing) must not trip set -e/pipefail
    [[ -z "$miss" ]] || die "teleport: target $host is missing: $miss— install them there first"
    local stage; stage=$(mktemp -d); _TP_STAGE="$stage"
    trap 'rm -rf "${_TP_STAGE:-}"' EXIT RETURN   # EXIT too: die aborts the shell without firing RETURN
    if [[ "$mode" == clone ]]; then
        if [[ "$agent" == codex ]]; then
            _TP_PY rewrite-clone-codex "$src_jsonl" "$uuid" "$new_uuid" "$tgt_cwd" > "$stage/$rname" || die "teleport: clone rewrite failed"
            [[ -s "$stage/$rname" ]] || die "teleport: clone rewrite produced no output"
        else
        _TP_PY rewrite-clone "$src_jsonl" "$uuid" "$new_uuid" > "$stage/$new_uuid.jsonl" || die "teleport: clone rewrite failed"
        fi
    else cp -p "$src_jsonl" "$stage/$rname"; fi
    printf '%s\n' "$briefing" > "$stage/brief.md"
    if [[ "$agent" == codex ]]; then
        # id-based collision check ON THE TARGET (filename carries a timestamp, so `test -e` can't see a re-send)
        local dups; dups=$(ssh "$host" "$(_tp_cx_remote_cmd has "$new_uuid" "")") || die "teleport: remote existence check failed on $host"
        if [[ -n "$dups" ]] && (( ! force )); then
            die "teleport: target already holds a rollout for $new_uuid: $host:$dups (pass --force)"
        fi
        ssh "$host" "mkdir -p $rdir" || die "teleport: remote mkdir failed"
        rsync -aP "$stage/$rname" "$host:$rjsonl.tmp" || die "teleport: rsync of transcript failed"
        # tmp verified shipped -> drop every old rollout for this id -> move into place
        ssh "$host" "$(_tp_cx_remote_cmd swap "$new_uuid" "$rjsonl")" || die "teleport: remote install of rollout failed (tmp left at $host:$rjsonl.tmp)"
    else
    if (( ! force )) && ssh "$host" "test -e $rjsonl"; then
        die "teleport: target transcript already exists: $host:$rjsonl (pass --force)"
    fi
    ssh "$host" "mkdir -p $rdir" || die "teleport: remote mkdir failed"
    rsync -aP "$stage/$new_uuid.jsonl" "$host:$rjsonl" || die "teleport: rsync of transcript failed"
    fi
    local mem_note="none"
    if [[ "$agent" != codex && -d "$src_dir/memory" ]]; then
        if ssh "$host" "test -e $rdir/memory"; then mem_note="skipped (target already has memory/ — not overwritten)"
        else rsync -aP "$src_dir/memory" "$host:$rdir/" || die "teleport: rsync of memory failed"; mem_note="shipped"; fi
    fi
    rsync -a "$stage/brief.md" "$host:$brief_remote" || die "teleport: rsync of briefing failed"
    echo "TELEPORTED: $uuid -> $new_uuid ($mode) to $host:$rjsonl  (memory: $mem_note)"
    local out rc; out=$(ssh "$host" "$spawn" 2>&1); rc=$?
    echo "$out"
    (( rc == 0 )) || die "teleport: spawn on $host failed (transcript is shipped; retry: ssh $host \"$spawn\")"
    echo "landed as '$lname' on $host — briefing delivered as the spawn seed (not pane-verified)"
}

# teleport preflight <dir>...: SOURCE-side check before moving project files. Per project: git
# state + important gitignored files -> recommend clone vs rsync. Informational (always exit 0).
_tp_preflight() {
    [[ $# -ge 1 ]] || die "usage: $PROG teleport preflight <project-dir> [<project-dir> ...]"
    local junk='(^|/)(\.venv|venv|\.tox|node_modules|__pycache__|\.pytest_cache|\.mypy_cache|\.ruff_cache|\.cache|\.DS_Store|\.idea|\.vscode|dist|build|out|target|\.next|\.nuxt|\.svelte-kit|coverage|\.coverage|htmlcov|.*\.egg-info|.*\.pyc|.*\.pyo|.*\.class|uv\.lock|\.gradle|\.terraform)(/|$)'
    local dir
    for dir in "$@"; do
        printf '\n=== %s ===\n' "$dir"
        if [[ ! -d "$dir/.git" ]]; then
            echo "  not a git repo -> rsync if you want it on the target (can't git clone)"
            continue
        fi
        (
            cd "$dir" || exit 0
            local dirty important ahead=0 up upnote=""
            dirty=$(git status --porcelain 2>/dev/null)
            important=$(git ls-files --others --ignored --exclude-standard 2>/dev/null | grep -vE "$junk" || true)
            if up=$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null); then
                ahead=$(git rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)
            else
                up="(none)"; upnote="no upstream branch - nothing to pull from on the target"
            fi
            [[ -n "$dirty" ]] && { echo "  UNCOMMITTED:"; echo "$dirty" | sed 's/^/      /'; }
            (( ahead > 0 )) && echo "  UNPUSHED: $ahead commit(s) ahead of $up"
            [[ -n "$upnote" ]] && echo "  NOTE: $upnote"
            [[ -n "$important" ]] && { echo "  GITIGNORED (a git clone would NOT carry these):"; echo "$important" | sed 's/^/      /'; }
            if [[ -n "$dirty" || -n "$important" || -n "$upnote" ]]; then
                echo "  -> recommend: rsync - has local state a git clone would miss"
            elif (( ahead > 0 )); then
                echo "  -> recommend: push first, then clone/pull on target (or rsync the unpushed work)"
            else
                echo "  -> recommend: clone - clean & pushed; git clone/pull on the target is enough"
            fi
        )
    done
    printf '\nRun this on the SOURCE, before transfer: after landing, the resumed agent is on the\nTARGET and cannot inspect the source working tree.\n'
}

# teleport rsync <src> <dst> [--dry-run] [--delete] [--exclude-from F] [--yes]: size-gated project
# copy. Over $RSYNC_CONFIRM_THRESHOLD_MB (default 200) aborts with a per-dir breakdown until --yes.
# Excludes build noise; INCLUDES .git/ and .env*.
_tp_rsync() {
    local dry=0 del=0 force=0 xfrom="" a
    local -a pos=()
    while [[ $# -gt 0 ]]; do
        a="$1"
        case "$a" in
            --dry-run) dry=1; shift ;;
            --delete) del=1; shift ;;
            --yes|-y) force=1; shift ;;
            --exclude-from) [[ -n "${2:-}" ]] || die "teleport rsync: --exclude-from requires a file"; xfrom="$2"; shift 2 ;;
            *) pos+=("$a"); shift ;;
        esac
    done
    (( ${#pos[@]} == 2 )) || die "usage: $PROG teleport rsync <src> <dst> [--dry-run] [--delete] [--exclude-from <file>] [--yes]"
    local src="${pos[0]}" dst="${pos[1]}"
    local src_disp="${src%/}" dst_disp="${dst%/}"
    [[ "$src" == */ ]] || src="$src/"
    local -a ex=(--exclude .DS_Store --exclude __pycache__ --exclude '*.pyc' --exclude .pytest_cache
        --exclude node_modules --exclude .venv --exclude venv --exclude dist --exclude build
        --exclude .next --exclude .nuxt --exclude target --exclude out --exclude .turbo --exclude .parcel-cache)
    if [[ -n "$xfrom" ]]; then
        [[ -f "$xfrom" ]] || die "teleport rsync: exclude-from file not found: $xfrom"
        ex+=(--exclude-from "$xfrom")
    fi
    if [[ "$src" != *:* && -f "${src%/}/.handoff-ignore" ]]; then
        ex+=(--exclude-from "${src%/}/.handoff-ignore"); echo "Using ${src%/}/.handoff-ignore for additional excludes"
    fi
    echo ">>> Pre-flight"
    echo "  Source:  $src_disp"
    echo "  Target:  $dst_disp"
    (( del )) && echo "  Mode:    --delete (target's extra files WILL be removed)"
    (( dry )) && echo "  Mode:    --dry-run (no files written)"
    if [[ "$src" != *:* && -d "$src" ]]; then
        echo "  Size:    ~$(du -sh "$src" 2>/dev/null | cut -f1) (before excludes)"
        local size_mb thr="${RSYNC_CONFIRM_THRESHOLD_MB:-200}"
        size_mb=$(du -sm "$src" 2>/dev/null | cut -f1); size_mb=${size_mb:-0}
        if (( size_mb > thr && !force && !dry )); then
            echo
            warn "size gate: ${size_mb} MB > ${thr} MB threshold. Per-dir breakdown:"
            du -sh "${src%/}"/*/ 2>/dev/null | sort -rh | head -10 | sed 's/^/    /'
            die "teleport rsync: large transfer blocked. Show the breakdown to the user and ask what to bring (often: git clone for tracked files + rsync only the needed gitignored dirs). Re-run with --yes once scope is confirmed."
        fi
        if (cd "$src" && git rev-parse --git-dir >/dev/null 2>&1); then
            local dirty; dirty=$(cd "$src" && git status --porcelain 2>/dev/null | wc -l | tr -d ' ')
            if (( dirty > 0 )); then warn "source has $dirty uncommitted file(s) - will be transferred as-is."
            else echo "source git tree is clean."; fi
        fi
    fi
    local -a opts=(-a -P --human-readable)
    (( dry )) && opts+=(--dry-run)
    (( del )) && opts+=(--delete)
    echo ">>> rsync ${opts[*]} <excludes> $src_disp/ -> $dst_disp"
    rsync "${opts[@]}" "${ex[@]}" "$src" "$dst" || die "teleport rsync: rsync failed"
    if (( dry )); then echo "Dry-run complete. Re-run without --dry-run to apply."
    else echo "Transfer complete. Recreate excluded artifacts on the target if needed (npm install, pip install)."; fi
}

# teleport config-delta <target-host>: read-only diff of this machine's ~/.claude/settings.json vs
# the target's (over ssh): marketplaces, plugins, hooks, MCP; flags Mac-only plugins.
_tp_config_delta() {
    [[ $# -eq 1 ]] || die "usage: $PROG teleport config-delta <target-host>"
    local target="$1" src tgt
    src=$(cat "$HOME/.claude/settings.json" 2>/dev/null || echo '{}')
    tgt=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" 'cat ~/.claude/settings.json 2>/dev/null || echo "{}"') \
        || die "teleport config-delta: couldn't read target config over ssh ($target)"
    SRC="$src" TGT="$tgt" python3 <<'PY'
import json, os
src = json.loads(os.environ.get("SRC") or "{}")
tgt = json.loads(os.environ.get("TGT") or "{}")
MAC_ONLY = {"things", "ai-yolo-modes", "use-withcorp-on-access-failure"}
def keys(d, *path):
    cur = d
    for p in path:
        cur = (cur or {}).get(p, {})
    return set(cur.keys()) if isinstance(cur, dict) else set()
base = lambda n: n.split("@", 1)[0]
changed = False
add_mkt = keys(src, "extraKnownMarketplaces") - keys(tgt, "extraKnownMarketplaces")
if add_mkt:
    changed = True
    print("MARKETPLACES to add on target (copy the entry verbatim; private repos need `gh auth login`):")
    for m in sorted(add_mkt): print(f"  + {m}")
add_pl = keys(src, "enabledPlugins") - keys(tgt, "enabledPlugins")
if add_pl:
    changed = True
    print("PLUGINS on source but not target (install: `claude plugin install <name>@<marketplace>`):")
    for p in sorted(add_pl):
        tag = "   ! Mac-only - likely SKIP" if base(p) in MAC_ONLY else ""
        print(f"  + {p}{tag}")
if keys(src, "hooks"):
    changed = True
    print("HOOKS defined on source (review before copying - often call platform-specific binaries):")
    for h in sorted(keys(src, "hooks")): print(f"  ~ {h}")
if keys(src, "mcpServers"):
    changed = True
    print("MCP servers on source (usually DON'T transfer - OAuth / local-process creds won't move):")
    for s in sorted(keys(src, "mcpServers")): print(f"  ~ {s}")
if not changed:
    print("target already mirrors source - nothing to migrate.")
PY
}

# Does a codex rollout for <id> exist under <sessions-root>, other than <exclude>?
# Prints the first match (empty if none). Portable (python os.walk). The same
# scan runs over ssh on the TARGET host (filename `test -e` can't catch a re-send).
_tp_codex_has_id() {
    python3 -c 'import os,sys
root,u,ex=sys.argv[1:4]
for d,_,fs in os.walk(root):
    for f in sorted(fs):
        if f.startswith("rollout-") and f.endswith("-"+u+".jsonl"):
            q=os.path.join(d,f)
            if q!=ex:
                print(q); sys.exit(0)' "$1" "$2" "${3:-}"
}

# Codex localhost relocate. Called from cmd_teleport (dynamic scope: uuid mode
# src_jsonl src_cwd tgt_cwd dry force). No index row, no memory/ (spike finding).
# Existence is ID-based, not filename-based (the filename carries a timestamp).
_tp_local_codex() {
    local new_uuid="$uuid" tgt_dir tgt_jsonl now root="$HOME/.codex/sessions"
    [[ "$mode" == clone ]] && new_uuid=$(python3 -c 'import uuid;print(uuid.uuid4())')
    now=$(date +%Y/%m/%d/%Y-%m-%dT%H-%M-%S)   # one date call: dir and filename can't disagree
    tgt_dir="$root/${now%/*}"
    tgt_jsonl="$tgt_dir/rollout-${now##*/}-$new_uuid.jsonl"
    local noop=0 exists_action="" dup
    if [[ "$mode" == migrate ]]; then
        noop=1   # id unchanged: it is already in the store (the source itself)
        exists_action="no-op: $uuid already in ~/.codex/sessions (migrate localhost writes nothing)"
    else
        dup=$(_tp_codex_has_id "$root" "$new_uuid" "$src_jsonl")
        if [[ -n "$dup" ]]; then
            if (( force )); then exists_action="would overwrite existing $dup (--force)"
            else exists_action="would refuse: rollout for $new_uuid already exists: $dup (use --force to overwrite)"; fi
        fi
    fi
    if (( dry )); then
        cat <<PLAN
teleport plan (dry-run, nothing copied)
  agent:       $agent
  mode:        $mode
  source:      $src_jsonl  (cwd $src_cwd)
  target:      localhost   (cwd $tgt_cwd)
  transcript:  $tgt_jsonl
  uuid:        $uuid -> $new_uuid
  memory:      none (codex has no per-project memory/)
  existing:    ${exists_action:-none}
  landing:     localhost: no spawn
PLAN
        return 0
    fi
    if (( noop )); then
        echo "already in ~/.codex/sessions (migrate localhost is a no-op; codex resumes in the launch cwd)"
        echo "localhost: no spawn (resume with: codex resume $uuid in $tgt_cwd)"
        return 0
    fi
    if [[ -n "$exists_action" && $force -eq 0 ]]; then
        die "teleport: rollout for $new_uuid already exists: $dup (refusing to overwrite; pass --force)"
    fi
    mkdir -p "$tgt_dir"
    _TP_PY rewrite-clone-codex "$src_jsonl" "$uuid" "$new_uuid" "$tgt_cwd" > "$tgt_jsonl.tmp" \
        || { rm -f "$tgt_jsonl.tmp"; die "teleport: clone rewrite failed"; }
    [[ -s "$tgt_jsonl.tmp" ]] || { rm -f "$tgt_jsonl.tmp"; die "teleport: clone rewrite produced no output"; }
    # only now (rewrite verified) remove every old rollout for this id, then move into place
    local old
    while old=$(_tp_codex_has_id "$root" "$new_uuid" "$src_jsonl") && [[ -n "$old" ]]; do rm -f "$old" || break; done
    mv "$tgt_jsonl.tmp" "$tgt_jsonl"
    echo "TELEPORTED: $uuid -> $new_uuid ($mode) $tgt_jsonl"
    echo "localhost: no spawn (resume with: codex resume $new_uuid in $tgt_cwd)"
}

cmd_teleport() {
    if [[ "${1:-}" == exit-worktree ]]; then shift; _tp_exit_worktree "$@"; return; fi
    if [[ "${1:-}" == preflight ]]; then shift; _tp_preflight "$@"; return; fi
    if [[ "${1:-}" == rsync ]]; then shift; _tp_rsync "$@"; return; fi
    if [[ "${1:-}" == config-delta ]]; then shift; _tp_config_delta "$@"; return; fi
    local query="" target="" to=auto mode=clone tcwd="" note="" rc_on=1 allow_wt=0
    local model="" effort="" name="" dry=0 force=0 a
    local -a pos=()
    while [[ $# -gt 0 ]]; do
        a="$1"
        case "$a" in
            --to)        [[ -n "${2:-}" ]] || die "teleport: --to requires auto|bb|herdr|tmux"; to="$2"; shift 2 ;;
            --clone)     mode=clone; shift ;;
            --migrate)   mode=migrate; shift ;;
            --target-cwd) [[ -n "${2:-}" ]] || die "teleport: --target-cwd requires a path"; tcwd="$2"; shift 2 ;;
            --note)      [[ -n "${2:-}" ]] || die "teleport: --note requires text"; note="$2"; shift 2 ;;
            --no-remote-control) rc_on=0; shift ;;
            --allow-worktree) allow_wt=1; shift ;;
            --model)     [[ -n "${2:-}" ]] || die "teleport: --model requires a value"; model="$2"; shift 2 ;;
            --effort)    [[ -n "${2:-}" ]] || die "teleport: --effort requires a value"; effort="$2"; shift 2 ;;
            --name)      [[ -n "${2:-}" ]] || die "teleport: --name requires a title"; name="$2"; shift 2 ;;
            --dry-run)   dry=1; shift ;;
            --force)     force=1; shift ;;
            -*)          die "teleport: unknown flag '$a'" ;;
            *)           pos+=("$a"); shift ;;
        esac
    done
    query="${pos[0]:-}"; target="${pos[1]:-}"
    [[ -n "$query" && -n "$target" ]] || die "usage: $PROG teleport <session|uuid> <target-host|localhost> [--to auto|bb|herdr|tmux] [--clone|--migrate] [--target-cwd P] [--note T] [--no-remote-control] [--allow-worktree] [--model M] [--effort E] [--name T] [--dry-run]"

    # --- resolve session → uuid (bare 36-char uuid used as-is)
    local uuid="$query" projects="$HOME/.claude/projects"
    [[ "$uuid" =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]] \
        || die "teleport: '$query' is not a session uuid (named-session lookup not wired yet)"
    local src_jsonl="" agent=claude src_dir="" src_enc="" src_cwd=""
    src_jsonl=$(ls -1 "$projects"/*/"$uuid".jsonl 2>/dev/null | head -1) || true
    if [[ -n "$src_jsonl" && -f "$src_jsonl" ]]; then
        agent=claude
        src_dir=$(dirname "$src_jsonl"); src_enc=$(basename "$src_dir")
        src_cwd=$(_TP_PY detect-cwd "$src_jsonl" "$src_enc") || die "teleport: couldn't detect source cwd"
    else
        # portable newest-by-mtime pick (BSD find has no -printf)
        src_jsonl=$(python3 -c 'import os,sys
root,u=sys.argv[1:3];best=None
for d,_,fs in os.walk(root):
    for f in fs:
        if f.startswith("rollout-") and f.endswith("-"+u+".jsonl"):
            q=os.path.join(d,f);m=os.path.getmtime(q)
            if best is None or m>best[0]:best=(m,q)
print(best[1] if best else "")' "$HOME/.codex/sessions" "$uuid" 2>/dev/null) || true
        [[ -n "$src_jsonl" && -f "$src_jsonl" ]] \
            || die "teleport: no session $uuid in ~/.claude/projects/*/ or ~/.codex/sessions/"
        agent=codex
        src_dir=$(dirname "$src_jsonl")
        src_cwd=$(_TP_PY detect-codex-cwd "$src_jsonl") || die "teleport: couldn't detect source cwd"
    fi
    [[ -n "$src_cwd" ]] || die "teleport: couldn't detect source cwd"

    # --- worktree guard (live /proc cwd or last transcript cwd)
    if (( ! allow_wt )); then
        local live; live=$(_tp_live_cwd "$uuid")
        if _TP_PY is-worktree-cwd "$src_cwd" || { [[ -n "$live" ]] && _TP_PY is-worktree-cwd "$live"; }; then
            [[ "$agent" == codex ]] && die "teleport: session cwd is a git worktree (${live:-$src_cwd}); codex worktree relocation isn't supported (pass --allow-worktree to bypass the guard)"
            die "teleport: session cwd is a git worktree (${live:-$src_cwd}); relocating it would break it. Run '$PROG teleport exit-worktree' first, or pass --allow-worktree"
        fi
    fi

    # --- target cwd: explicit, else rebase /Users/<u> -> /home/<u>, else same as source
    [[ -z "$tcwd" || "$tcwd" == /* ]] || die "teleport: --target-cwd must be an absolute path (got '$tcwd')"
    local tgt_cwd="$tcwd"
    if [[ -z "$tgt_cwd" ]]; then
        tgt_cwd="$src_cwd"
        [[ "$tgt_cwd" == /Users/* ]] && tgt_cwd="/home/${tgt_cwd#/Users/}"
    fi
    if [[ "$target" != localhost ]]; then
        _tp_remote   # uses this function's locals (dynamic scope); _tp_remote resolves symlinks over ssh (not in --dry-run)
        return $?
    fi
    [[ -d "$tgt_cwd" ]] && tgt_cwd=$(cd "$tgt_cwd" && pwd -P)   # resolve symlinks on the target
    if [[ "$agent" == codex ]]; then
        _tp_local_codex   # uses this function's locals (dynamic scope)
        return $?
    fi
    local tgt_enc tgt_dir; tgt_enc=$(_TP_PY encode-cwd "$tgt_cwd"); tgt_dir="$projects/$tgt_enc"

    local new_uuid="$uuid" tgt_jsonl mem_action
    [[ "$mode" == clone ]] && new_uuid=$(python3 -c 'import uuid;print(uuid.uuid4())')
    tgt_jsonl="$tgt_dir/$new_uuid.jsonl"
    # Same uuid in several project dirs: if the first match is the target itself, use another as the source.
    if [[ "$src_jsonl" == "$tgt_jsonl" ]]; then
        local alt; alt=$(ls -1 "$projects"/*/"$uuid".jsonl 2>/dev/null | grep -vxF "$tgt_jsonl" | head -1)
        [[ -n "$alt" ]] && { src_jsonl="$alt"; src_dir=$(dirname "$alt"); }
    fi
    local exists_action=""
    if [[ -e "$tgt_jsonl" && "$src_jsonl" != "$tgt_jsonl" ]]; then
        if (( force )); then exists_action="would overwrite existing $tgt_jsonl (--force)"
        else exists_action="would refuse: $tgt_jsonl already exists (use --force to overwrite)"; fi
    fi
    if [[ ! -d "$src_dir/memory" ]]; then mem_action="none (source has no memory/)"
    elif [[ "$src_dir" == "$tgt_dir" ]]; then mem_action="skip (same project dir)"
    elif [[ -e "$tgt_dir/memory" ]]; then mem_action="skip (target already has memory/ — not overwritten)"
    else mem_action="copy"; fi

    if (( dry )); then
        cat <<PLAN
teleport plan (dry-run, nothing copied)
  mode:        $mode
  source:      $src_jsonl  (cwd $src_cwd)
  target:      localhost   (cwd $tgt_cwd)
  transcript:  $tgt_jsonl
  uuid:        $uuid -> $new_uuid
  memory:      $mem_action
  existing:    ${exists_action:-none}
  landing:     localhost: no spawn
PLAN
        return 0
    fi

    # --- stage + copy
    if [[ -n "$exists_action" && $force -eq 0 ]]; then
        die "teleport: target transcript already exists: $tgt_jsonl (refusing to overwrite; pass --force)"
    fi
    mkdir -p "$tgt_dir"
    if [[ "$mode" == clone ]]; then
        _TP_PY rewrite-clone "$src_jsonl" "$uuid" "$new_uuid" > "$tgt_jsonl.tmp" \
            || { rm -f "$tgt_jsonl.tmp"; die "teleport: clone rewrite failed"; }
        mv "$tgt_jsonl.tmp" "$tgt_jsonl"
    else
        [[ "$src_jsonl" == "$tgt_jsonl" ]] || cp -p "$src_jsonl" "$tgt_jsonl"
    fi
    case "$mem_action" in
        copy) cp -a "$src_dir/memory" "$tgt_dir/memory" ;;
        skip*) warn "teleport: memory/ $mem_action" ;;
    esac
    echo "TELEPORTED: $uuid -> $new_uuid ($mode) $tgt_jsonl"
    echo "localhost: no spawn (resume with: claude --resume $new_uuid in $tgt_cwd)"
}
