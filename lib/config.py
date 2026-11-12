#!/usr/bin/env python3
"""agent-sessions settings loader.

`config.py load <file>` prints shell assignments for bash to eval:
  CFG_<key>=…  SRC_<key>=…                     top-level keys (default|config|env)
  AGENTS_CONFIGURED='claude codex …'          agents that have an [agents.<name>] table or a built-in profile
  AG_<agent>_<key>=…                          per-agent keys from [agents.<name>]
Precedence: built-in default < config file < AGENT_SESSIONS_<KEY> env (top-level keys only).
Command-line flags are applied on top by the bash side.

TOML is parsed with tomllib (Python ≥3.11); older Pythons (macOS system python) use a minimal
parser covering `key = "value"` lines and `[agents.<name>]` tables — all this config uses.
"""
import os
import re
import shlex
import sys

DEFAULTS = {
    "backend": "auto",              # auto | tmux | herdr
    "default_agent": "claude",      # which agent `spawn` starts without --agent
    "rc_prefix": "",                # prepended to session titles, e.g. "dev-serv-in/"
    "message_header": "[from {from} — to reply: agent-sessions send '{from}' \"<your answer>\"]",
    "herdr_bin": "",
}
AGENT_KEYS = ("permission_mode", "model", "effort", "bin", "extra_args", "command", "herdr_kind",
              "ready_regex", "exit_cmd")
BUILTIN_AGENTS = ("claude", "codex")
# Built-in per-agent defaults (keep today's behaviour when no config file exists).
AGENT_DEFAULTS = {"claude": {"permission_mode": "bypass"}, "codex": {"permission_mode": "bypass"}}


def _mini_toml(text):
    out = {}
    cur = out
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m = re.match(r"^\[([A-Za-z0-9_.-]+)\]$", line)
        if m:
            cur = out
            for part in m.group(1).split("."):
                cur = cur.setdefault(part, {})
            continue
        m = re.match(r'^([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+?)\s*$', line)
        if not m:
            continue
        key, val = m.group(1), m.group(2)
        if val.startswith('"'):
            m2 = re.match(r'^"((?:[^"\\]|\\.)*)"', val)
            val = m2.group(1).replace('\\"', '"').replace("\\\\", "\\") if m2 else val
        elif val.startswith("'"):
            m2 = re.match(r"^'([^']*)'", val)
            val = m2.group(1) if m2 else val
        else:
            val = val.split("#", 1)[0].strip()
        cur[key] = val
    return out


def read_file(path):
    if not path or not os.path.exists(path):
        return {}
    raw = open(path, "rb").read()
    try:
        import tomllib  # py3.11+
        return tomllib.loads(raw.decode())
    except ImportError:
        return _mini_toml(raw.decode())
    except Exception as e:
        sys.stderr.write(f"agent-sessions: cannot parse {path}: {e}\n")
        sys.exit(1)


def sh(name, val):
    print(f"{name}={shlex.quote(str(val))}")


def main():
    if len(sys.argv) != 3 or sys.argv[1] != "load":
        sys.exit("usage: config.py load <file>")
    data = read_file(sys.argv[2])
    agents_tbl = data.get("agents", {}) if isinstance(data.get("agents"), dict) else {}
    for key in data:
        if key not in DEFAULTS and key != "agents":
            sys.stderr.write(f"agent-sessions: warning: unknown config key '{key}'\n")
    for key, default in DEFAULTS.items():
        env = os.environ.get("AGENT_SESSIONS_" + key.upper())
        if env is not None:
            val, src = env, "env"
        elif key in data:
            val, src = data[key], "config"
        else:
            val, src = default, "default"
        sh(f"CFG_{key}", val)
        sh(f"SRC_{key}", src)
    names = list(BUILTIN_AGENTS) + [a for a in agents_tbl if a not in BUILTIN_AGENTS]
    for a in names:
        if not re.match(r"^[a-z][a-z0-9_]*$", a):
            sys.stderr.write(f"agent-sessions: warning: agent name '{a}' must be [a-z][a-z0-9_]* — skipped\n")
            continue
        tbl = agents_tbl.get(a, {}) or {}
        for k in tbl:
            if k not in AGENT_KEYS:
                sys.stderr.write(f"agent-sessions: warning: unknown key '{k}' in [agents.{a}]\n")
        for k in AGENT_KEYS:
            sh(f"AG_{a}_{k}", tbl.get(k, AGENT_DEFAULTS.get(a, {}).get(k, "")))
    sh("AGENTS_CONFIGURED", " ".join(a for a in names if re.match(r"^[a-z][a-z0-9_]*$", a)))


if __name__ == "__main__":
    main()
