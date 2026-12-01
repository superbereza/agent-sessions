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

# --- contract (stubs; filled in by later tasks) ---------------------------
_bb_todo() { echo "bb backend: '${1:-this}' not yet implemented" >&2; return 1; }
bb_spawn()      { _bb_todo spawn; }
bb_ls()         { _bb_todo ls; }
bb_resolve()    { _bb_todo resolve; }
bb_send()       { _bb_todo send; }
bb_kill()       { _bb_todo kill; }
bb_kill_all()   { _bb_todo kill_all; }
bb_refresh()    { _bb_todo refresh; }
bb_self_close() { echo "self-close is not supported on the bb backend (a bb thread is not a PTY this process runs in)" >&2; return 1; }
bb_whoami()     { echo "whoami is not supported on the bb backend" >&2; return 1; }
