# shellcheck shell=bash
# Agent profiles for agent-sessions — sourced by bin/agent-sessions.
# An AGENT is the CLI that runs inside a session (claude, codex, or any command from the config).
# A BACKEND (lib/backend-*.sh) is where the session lives (tmux, herdr). The two are independent.
#
# Profile contract — implement agent_<name>_<fn>; anything missing falls back to agent_generic_<fn>:
#   bin              print the absolute path of the agent's executable
#   args TITLE       fill the global array AGENT_ARGS with launch argv (without the executable),
#                    from the effective permission_mode / model / effort / extra_args / OPT_resume
#   kind             herdr --kind for `herdr agent start` ("" = herdr starts it as a plain command)
#   ready_re         ERE that marks "TUI ready for input" in a tmux pane ("" = just wait a moment)
#   pretrust PATH    pre-accept the agent's "trust this folder?" dialog for PATH
#   blocked_re       ERE of a startup dialog that would swallow the seed prompt ("" = none known)
#   has_rc           exit 0 if the agent names a phone/web Remote Control chat at launch (only claude)
#   exit_cmd         what to type to quit it cleanly (used by `heal`)
#   tmux_prefix      tmux session name prefix: "<prefix>—<title>"
#
# Call through `ag <fn> …` — it dispatches on $AGENT.

AGENT=""
ag() {
    local fn="$1"; shift
    if declare -F "agent_${AGENT}_${fn}" >/dev/null; then "agent_${AGENT}_${fn}" "$@"
    else "agent_generic_${fn}" "$@"; fi
}
# agcfg <key> — this agent's [agents.<name>] value.
agcfg() { local v="AG_${AGENT}_$1"; printf '%s' "${!v:-}"; }
# ageff <key> — command-line override if given, else the agent's config value.
ageff() { local o="OPT_$1"; if [[ -n "${!o:-}" ]]; then printf '%s' "${!o}"; else agcfg "$1"; fi; }

# _split_into <array-name> <string> — shell-word split (quotes respected) and append.
_split_into() {
    local __n="$1" __s="$2" __x
    [[ -n "$__s" ]] || return 0
    while IFS= read -r -d '' __x; do eval "$__n+=(\"\$__x\")"; done \
        < <(python3 -c 'import shlex,sys; [print(a, end="\0") for a in shlex.split(sys.argv[1])]' "$__s")
}

_resolve_exe() {   # _resolve_exe <configured-path-or-empty> <name> [fallback paths…]
    local cfg="$1" name="$2" c; shift 2
    if [[ -n "$cfg" ]]; then c="${cfg/#\~/$HOME}"; [[ -x "$c" ]] && { printf '%s\n' "$c"; return 0; }; return 1; fi
    c=$(command -v "$name" 2>/dev/null) && { printf '%s\n' "$c"; return 0; }
    for c in "$@"; do [[ -x "$c" ]] && { printf '%s\n' "$c"; return 0; }; done
    return 1
}

known_agent() {   # is $1 a usable agent name (built-in profile or [agents.<name>] with a command)?
    local a="$1" v
    [[ " $AGENTS_CONFIGURED " == *" $a "* ]] || return 1
    declare -F "agent_${a}_args" >/dev/null && return 0
    v="AG_${a}_command"; [[ -n "${!v:-}" ]]
}

# ---------------------------------------------------------------------------- claude
agent_claude_bin() {
    _resolve_exe "$(agcfg bin)" claude "$HOME/.npm-global/bin/claude" "$HOME/.local/bin/claude" \
        "$HOME/.claude/local/claude" /usr/local/bin/claude
}
agent_claude_args() {
    local title="$1" pm model effort
    pm=$(ageff permission_mode); model=$(ageff model); effort=$(ageff effort)
    AGENT_ARGS=()
    case "$pm" in
        bypass|bypassPermissions|dangerously-skip-permissions) AGENT_ARGS+=(--dangerously-skip-permissions) ;;
        ""|none) ;;
        *) AGENT_ARGS+=(--permission-mode "$pm") ;;
    esac
    # Name Remote Control AT LAUNCH (newer claude auto-attaches RC with a derived name; a later
    # /remote-control slash only opens the management dialog and ignores the name).
    AGENT_ARGS+=(--remote-control "$title")
    [[ -n "$OPT_resume" ]] && AGENT_ARGS+=(--resume "$OPT_resume")
    # Branch: fork the resumed conversation into a NEW session id. --session-id
    # pins that id (verified: claude honours it), so the fork is known up front
    # and can be registered immediately.
    if [[ -n "${OPT_fork:-}" && -n "$OPT_resume" ]]; then
        AGENT_ARGS+=(--fork-session)
        [[ -n "${OPT_session_id:-}" ]] && AGENT_ARGS+=(--session-id "$OPT_session_id")
    fi
    [[ -n "$model" ]] && AGENT_ARGS+=(--model "$model")
    [[ -n "$effort" ]] && AGENT_ARGS+=(--effort "$effort")
    _split_into AGENT_ARGS "$(agcfg extra_args)"
    return 0
}
agent_claude_kind() { echo claude; }
agent_claude_ready_re() { echo 'bypass permissions on|auto mode on|accept edits on|plan mode on|\? for shortcuts'; }
agent_claude_blocked_re() { echo 'Quick safety check|Do you trust the files|Resume session\?'; }
agent_claude_has_rc() { return 0; }
agent_claude_exit_cmd() { echo /exit; }
agent_claude_tmux_prefix() { echo cc; }
agent_claude_pretrust() {
    local abs_path="$1"
    [[ -f "$HOME/.claude.json" ]] || die "~/.claude.json not found — run 'claude' once to initialize"
    python3 - "$abs_path" <<'PYEOF'
import json, os, sys, tempfile
path = sys.argv[1]
sp = os.path.expanduser('~/.claude/settings.json')
os.makedirs(os.path.dirname(sp), exist_ok=True)
data = {}
if os.path.exists(sp):
    try: data = json.load(open(sp))
    except Exception: data = None
if data is not None and data.get('bypassPermissionsModeAccepted') is not True:
    data['bypassPermissionsModeAccepted'] = True
    json.dump(data, open(sp, 'w'), indent=2)
cp = os.path.expanduser('~/.claude.json')
cfg = json.load(open(cp))
entry = cfg.setdefault('projects', {}).setdefault(path, {})
if entry.get('hasTrustDialogAccepted') is not True:
    entry['hasTrustDialogAccepted'] = True
    for k, v in {'allowedTools': [], 'mcpContextUris': [], 'mcpServers': {},
                 'enabledMcpjsonServers': [], 'disabledMcpjsonServers': [],
                 'projectOnboardingSeenCount': 0, 'hasClaudeMdExternalIncludesApproved': False,
                 'hasClaudeMdExternalIncludesWarningShown': False, 'exampleFiles': []}.items():
        entry.setdefault(k, v)
    fd, tmp = tempfile.mkstemp(prefix='.claude.json.', dir=os.path.dirname(cp))
    with os.fdopen(fd, 'w') as f: json.dump(cfg, f, indent=2)
    os.replace(tmp, cp)
PYEOF
}

# ---------------------------------------------------------------------------- codex
agent_codex_bin() {
    _resolve_exe "$(agcfg bin)" codex "$HOME/.npm-global/bin/codex" "$HOME/.local/bin/codex" \
        /usr/local/bin/codex /opt/homebrew/bin/codex
}
agent_codex_args() {
    local pm model effort
    pm=$(ageff permission_mode); model=$(ageff model); effort=$(ageff effort)
    AGENT_ARGS=()
    [[ -n "$OPT_resume" ]] && AGENT_ARGS+=(resume "$OPT_resume")   # `codex resume <id> [flags]`
    case "$pm" in
        bypass|yolo|dangerously-bypass) AGENT_ARGS+=(--dangerously-bypass-approvals-and-sandbox) ;;
        auto)      AGENT_ARGS+=(-s workspace-write -a on-request) ;;
        read-only) AGENT_ARGS+=(-s read-only -a on-request) ;;
        ""|default|none) ;;
        *) die "codex: unknown permission_mode '$pm' (bypass | auto | read-only | default)" ;;
    esac
    [[ -n "$model" ]] && AGENT_ARGS+=(-m "$model")
    [[ -n "$effort" ]] && AGENT_ARGS+=(-c "model_reasoning_effort=\"$effort\"")
    _split_into AGENT_ARGS "$(agcfg extra_args)"
    return 0
}
agent_codex_kind() { echo codex; }
agent_codex_ready_re() { echo 'OpenAI Codex \(v|/model to change'; }
agent_codex_blocked_re() { echo 'needs review before it can run|Do you trust the contents of this directory|Session = latest cwd recorded in the'; }
agent_codex_has_rc() { return 1; }
agent_codex_exit_cmd() { echo /quit; }
agent_codex_tmux_prefix() { echo cx; }
agent_codex_pretrust() {   # [projects."<path>"] trust_level = "trusted" in ~/.codex/config.toml
    local cfg="$HOME/.codex/config.toml"
    mkdir -p "$HOME/.codex"
    python3 - "$1" "$cfg" <<'PYEOF'
import os, sys
path, cfg = sys.argv[1], sys.argv[2]
text = open(cfg).read() if os.path.exists(cfg) else ""
hdr = '[projects."%s"]' % path.replace('\\', '\\\\').replace('"', '\\"')
if hdr not in text:
    sep = "" if (not text or text.endswith("\n\n")) else ("\n" if text.endswith("\n") else "\n\n")
    tmp = cfg + ".agent-sessions.tmp"
    open(tmp, "w").write(text + sep + hdr + '\ntrust_level = "trusted"\n')
    os.replace(tmp, cfg)
PYEOF
}

# ---------------------------------------------------------------------------- generic (any CLI)
# [agents.<name>]  command = "goose session"   (required)   herdr_kind / ready_regex / exit_cmd optional
agent_generic_bin() {
    local -a w=(); _split_into w "$(agcfg command)"
    [[ ${#w[@]} -gt 0 ]] || return 1
    _resolve_exe "$(agcfg bin)" "${w[0]}"
}
agent_generic_args() {
    local -a w=(); _split_into w "$(agcfg command)"
    AGENT_ARGS=("${w[@]:1}")
    _split_into AGENT_ARGS "$(agcfg extra_args)"
    [[ -n "$OPT_resume" ]] && echo "agent-sessions: note: '$AGENT' has no resume mapping — --resume ignored (put it in command/extra_args)" >&2
    return 0
}
agent_generic_kind() { agcfg herdr_kind; }
agent_generic_ready_re() { agcfg ready_regex; }
agent_generic_blocked_re() { echo ""; }
agent_generic_has_rc() { return 1; }
agent_generic_exit_cmd() { local e; e=$(agcfg exit_cmd); echo "${e:-/exit}"; }
agent_generic_tmux_prefix() { echo "$AGENT"; }
agent_generic_pretrust() { return 0; }
