# lib/teleport.sh — `agent-sessions teleport`: move a Claude chat (and its project memory)
# to another machine/cwd. This file holds cmd_teleport; jsonl transforms live in lib/teleport.py.
# Task 2 scope: target == localhost (pure file-ops relocate) + --dry-run.
# Remote landing (ssh/rsync/spawn --resume on the target) is task 3.

_TP_PY() { python3 "$SCRIPT_ROOT/lib/teleport.py" "$@"; }

# Live /proc cwd of a running `claude … <uuid>` process, if any (empty otherwise).
_tp_live_cwd() {
    local uuid="$1" p
    for p in /proc/[0-9]*; do
        [[ -r "$p/cmdline" ]] || continue
        if tr '\0' ' ' < "$p/cmdline" 2>/dev/null | grep -q -- "claude.*$uuid"; then
            readlink "$p/cwd" 2>/dev/null && return 0
        fi
    done
    return 0
}

cmd_teleport() {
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
    [[ "$target" == localhost ]] || die "teleport: remote landing to '$target' is not implemented yet (task 3); only 'localhost' works"

    # --- resolve session → uuid (bare 36-char uuid used as-is)
    local uuid="$query" projects="$HOME/.claude/projects"
    [[ "$uuid" =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]] \
        || die "teleport: '$query' is not a session uuid (named-session lookup not wired yet)"
    local src_jsonl=""
    src_jsonl=$(ls -1 "$projects"/*/"$uuid".jsonl 2>/dev/null | head -1)
    [[ -n "$src_jsonl" && -f "$src_jsonl" ]] || die "teleport: no transcript for $uuid under $projects/*/"
    local src_dir src_enc src_cwd
    src_dir=$(dirname "$src_jsonl"); src_enc=$(basename "$src_dir")
    src_cwd=$(_TP_PY detect-cwd "$src_jsonl" "$src_enc") || die "teleport: couldn't detect source cwd"
    [[ -n "$src_cwd" ]] || die "teleport: couldn't detect source cwd"

    # --- worktree guard (live /proc cwd or last transcript cwd)
    if (( ! allow_wt )); then
        local live; live=$(_tp_live_cwd "$uuid")
        if _TP_PY is-worktree-cwd "$src_cwd" || { [[ -n "$live" ]] && _TP_PY is-worktree-cwd "$live"; }; then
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
    [[ -d "$tgt_cwd" ]] && tgt_cwd=$(cd "$tgt_cwd" && pwd -P)   # resolve symlinks on the target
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
