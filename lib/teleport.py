#!/usr/bin/env python3
"""teleport.py - pure jsonl transforms for `agent-sessions teleport`.

Ported from claude-session-teleport/lib/session-copy.sh. Importable (tests) and
callable as `python3 lib/teleport.py <sub> ...` (bash layer).
"""
import json
import re
import sys
from typing import Iterable


def encode_cwd(path: str) -> str:
    """Claude's lossy dir-name encoding: every non-alphanumeric char -> '-'."""
    return re.sub(r"[^A-Za-z0-9]", "-", path)


def detect_cwd(lines: Iterable[str], want_enc: str) -> str:
    """Last cwd whose encoding equals want_enc, else last cwd seen, else ''."""
    last, last_matching = "", ""
    for line in lines:
        try:
            d = json.loads(line)
        except Exception:
            continue
        c = d.get("cwd") if isinstance(d, dict) else None
        if not c:
            continue
        last = c
        if encode_cwd(c) == want_enc:
            last_matching = c
    return last_matching or last


def detect_model(lines: Iterable[str]) -> str:
    """Model of the last real assistant message (skipping '<synthetic>')."""
    last = ""
    for line in lines:
        try:
            d = json.loads(line)
        except Exception:
            continue
        if not isinstance(d, dict):
            continue
        m = d.get("message")
        if isinstance(m, dict) and d.get("type") == "assistant":
            mod = m.get("model")
            if mod and mod != "<synthetic>":
                last = mod
    return last


def rewrite_clone(lines: Iterable[str], old_uuid: str, new_uuid: str):
    """Clone transform -> (out_lines, kept, dropped_bridge).

    Drops bridge-session / system+bridge_status lines, deletes bridgeSessionId
    keys, then replaces old_uuid with new_uuid on every surviving line
    (including lines that are not valid JSON).
    """
    out_lines = []
    kept = dropped = 0
    for line in lines:
        try:
            d = json.loads(line)
            if isinstance(d, dict):
                if d.get("type") == "bridge-session":
                    dropped += 1
                    continue
                if d.get("type") == "system" and d.get("subtype") == "bridge_status":
                    dropped += 1
                    continue
                if "bridgeSessionId" in d:
                    del d["bridgeSessionId"]
            out = json.dumps(d, ensure_ascii=False) + "\n"
        except json.JSONDecodeError:
            out = line if line.endswith("\n") else line + "\n"
        out_lines.append(out.replace(old_uuid, new_uuid))
        kept += 1
    return out_lines, kept, dropped


def rewrite_clone_codex(lines: Iterable[str], old_id: str, new_id: str, new_cwd=None):
    """Codex clone transform -> (out_lines, kept). No bridge logic.

    Replaces the exact old_id with new_id on every line (turn_ids are distinct
    ids, so a full-id replace leaves them alone). On the session_meta line sets
    payload.session_id/id to new_id and, if new_cwd, payload.cwd and
    payload.runtime_workspace_roots=[new_cwd]; on turn_context lines it rebases
    payload.cwd (and payload.workdir if present) so `codex resume` shows no cwd picker.
    """
    out_lines = []
    kept = 0
    for line in lines:
        out = line if line.endswith("\n") else line + "\n"
        out = out.replace(old_id, new_id)
        try:
            d = json.loads(out)
        except json.JSONDecodeError:
            d = None
        if isinstance(d, dict) and d.get("type") == "session_meta" and isinstance(d.get("payload"), dict):
            p = d["payload"]
            p["session_id"] = new_id
            p["id"] = new_id
            if new_cwd:
                p["cwd"] = new_cwd
                p["runtime_workspace_roots"] = [new_cwd]
            out = json.dumps(d, ensure_ascii=False) + "\n"
        elif new_cwd and isinstance(d, dict) and d.get("type") == "turn_context" and isinstance(d.get("payload"), dict):
            p = d["payload"]
            p["cwd"] = new_cwd
            if "workdir" in p:
                p["workdir"] = new_cwd
            out = json.dumps(d, ensure_ascii=False) + "\n"
        out_lines.append(out)
        kept += 1
    return out_lines, kept


def detect_codex_cwd(lines: Iterable[str]) -> str:
    """payload.cwd of the session_meta line, else ''."""
    for line in lines:
        try:
            d = json.loads(line)
        except Exception:
            continue
        if isinstance(d, dict) and d.get("type") == "session_meta":
            p = d.get("payload")
            if isinstance(p, dict) and p.get("cwd"):
                return p["cwd"]
    return ""


def is_worktree_cwd(cwd: str) -> bool:
    return "/.claude/worktrees/" in cwd


def _read(path: str):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.readlines()


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: teleport.py encode-cwd|detect-cwd|detect-model|rewrite-clone|rewrite-clone-codex|detect-codex-cwd|is-worktree-cwd ...\n")
        return 2
    sub, args = argv[1], argv[2:]
    if sub == "encode-cwd" and len(args) == 1:
        print(encode_cwd(args[0]))
    elif sub == "detect-cwd" and len(args) == 2:
        print(detect_cwd(_read(args[0]), args[1]))
    elif sub == "detect-model" and len(args) == 1:
        print(detect_model(_read(args[0])))
    elif sub == "rewrite-clone" and len(args) == 3:
        out, kept, dropped = rewrite_clone(_read(args[0]), args[1], args[2])
        sys.stdout.write("".join(out))
        sys.stderr.write(f"  kept {kept} lines, dropped {dropped} bridge entries\n")
    elif sub == "rewrite-clone-codex" and len(args) in (3, 4):
        out, kept = rewrite_clone_codex(_read(args[0]), args[1], args[2], args[3] if len(args) == 4 else None)
        sys.stdout.write("".join(out))
        sys.stderr.write(f"  kept {kept} lines\n")
    elif sub == "detect-codex-cwd" and len(args) == 1:
        print(detect_codex_cwd(_read(args[0])))
    elif sub == "is-worktree-cwd" and len(args) == 1:
        return 0 if is_worktree_cwd(args[0]) else 1
    else:
        sys.stderr.write(f"teleport.py: bad subcommand or arguments: {sub}\n")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
