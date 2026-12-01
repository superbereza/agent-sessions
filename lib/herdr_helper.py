#!/usr/bin/env python3
"""JSON-side helpers for agent-sessions' herdr backend (bash does the orchestration).

Env: HERDR_BIN = herdr path, AS_REGISTRY = registry file.
Registry: sessions WE spawned, keyed by herdr agent name (or pane id for agents herdr can't name):
  {agent, title, cwd, workspace, pane, params:{permission_mode,model,effort}, args:[launch argv]}
herdr itself only remembers the conversation id and resumes panes with a bare `<agent> --resume`
— the registry keeps our launch parameters so `heal` can restore them after a herdr restart.

Subcommands:
  slug TITLE | taken NAME | ls | resolve QUERY | whoami | pane-of TARGET | pids PANE
  bridge PANE | ws-panes WS | reg-put KEY JSON | reg-del KEY | reg-get KEY | heal-plan
"""
import glob
import json
import os
import re
import subprocess
import sys
import tempfile

HERDR = os.environ.get("HERDR_BIN", "herdr")
REG = os.environ.get("AS_REGISTRY") or os.path.expanduser("~/.config/agent-sessions/herdr-sessions.json")


def herdr(*args):
    p = subprocess.run([HERDR, *args], capture_output=True, text=True)
    if p.returncode != 0:
        return None
    try:
        return json.loads(p.stdout)["result"]
    except Exception:
        return None


def agents():
    r = herdr("agent", "list") or {}
    return [a for a in r.get("agents", []) if a.get("agent")]


def panes():
    r = herdr("pane", "list") or {}
    return {p.get("pane_id"): p for p in r.get("panes", [])}


def fg(pane):
    """Foreground processes of a pane, minus the pane's own shell (what's left = the agent)."""
    r = herdr("pane", "process-info", "--pane", pane) or {}
    pi = r.get("process_info", {})
    shell = pi.get("shell_pid")
    return [p for p in pi.get("foreground_processes", []) if p.get("pid") != shell]


def fg_argv(pane):
    procs = fg(pane)
    return (procs[0].get("argv") or []) if procs else []


def title_from_argv(argv):
    for i, a in enumerate(argv):
        if a == "--remote-control" and i + 1 < len(argv):
            return argv[i + 1]
        if a.startswith("--remote-control="):
            return a.split("=", 1)[1]
    return ""


def transcript_title(agent, uuid):
    """Claude keeps the chat title in its transcript (custom-title / agent-name events) and it
    survives a bare `claude --resume` — the only local source of the title for sessions herdr
    resumed by itself or that someone else started. Reads only the tail of the file."""
    if agent != "claude" or not re.match(r"^[0-9a-f-]{36}$", uuid or ""):
        return ""
    for f in glob.glob(os.path.expanduser(f"~/.claude/projects/*/{uuid}.jsonl")):
        try:
            with open(f, "rb") as fh:
                fh.seek(0, 2); size = fh.tell(); fh.seek(max(0, size - 1_048_576))
                tail = fh.read().decode("utf-8", "ignore")
        except Exception:
            continue
        for line in reversed(tail.splitlines()):
            if '"custom-title"' in line or '"agent-name"' in line:
                try:
                    d = json.loads(line)
                except Exception:
                    continue
                t = d.get("customTitle") or d.get("agentName") or ""
                if t:
                    return t
    return ""


def reg_load():
    try:
        return json.load(open(REG))
    except Exception:
        return {}


def reg_save(d):
    os.makedirs(os.path.dirname(REG), exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".herdr-sessions.", dir=os.path.dirname(REG))
    with os.fdopen(fd, "w") as f:
        json.dump(d, f, indent=2, ensure_ascii=False)
    os.replace(tmp, REG)


def slug(title):
    s = re.sub(r"[^a-z0-9_-]+", "-", title.rsplit("/", 1)[-1].lower()).strip("-") or "agent"
    if not s[0].isalpha():
        s = "as-" + s
    return s[:32].rstrip("-")


def labels():
    r = herdr("workspace", "list") or {}
    return {w.get("workspace_id"): w.get("label", "") for w in r.get("workspaces", [])}


def live_rows():
    """[{key, name, pane, ws, status, title, cwd, uuid, label, agent}] — live agents + our plain-command panes."""
    reg = reg_load()
    by_pane = {v.get("pane"): (k, v) for k, v in reg.items()}
    lab = labels()
    rows, seen = [], set()
    for a in agents():
        pane = a.get("pane_id", "")
        seen.add(pane)
        name = a.get("name") or ""
        ent = reg.get(name) or (by_pane.get(pane) or (None, {}))[1]
        uuid = (a.get("agent_session") or {}).get("value", "")
        title = (title_from_argv(fg_argv(pane)) or ent.get("title", "")
                 or transcript_title(a.get("agent", ""), uuid))
        rows.append({"key": name or pane, "name": name, "pane": pane, "ws": a.get("workspace_id", ""),
                     "status": a.get("agent_status", ""), "title": title, "cwd": a.get("cwd", ""),
                     "uuid": (a.get("agent_session") or {}).get("value", ""),
                     "label": lab.get(a.get("workspace_id"), ""), "agent": a.get("agent", "")})
    pl = None
    for k, v in reg.items():                     # plain-command agents herdr doesn't recognise
        if v.get("pane") in seen:
            continue
        pl = pl if pl is not None else panes()
        p = pl.get(v.get("pane"))
        if not p:
            continue
        rows.append({"key": v["pane"], "name": "", "pane": v["pane"], "ws": p.get("workspace_id", ""),
                     "status": "-", "title": v.get("title", ""), "cwd": v.get("cwd", ""), "uuid": "",
                     "label": lab.get(p.get("workspace_id"), ""), "agent": v.get("agent", "")})
    return rows


def is_subseq(needle, hay):
    it = iter(hay)
    return all(any(x == y for y in it) for x in needle)


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    cmd, args = sys.argv[1], sys.argv[2:]

    if cmd == "slug":
        print(slug(args[0]))
    elif cmd == "taken":
        sys.exit(0 if args[0] in {a.get("name") for a in agents()} else 1)
    elif cmd == "ls":
        rows = live_rows()
        if not rows:
            print("(no agents running in herdr)")
            return
        print(f"{'SESSION (title, or [workspace])':<40}  {'AGENT':<7}  {'NAME':<16}  {'PANE':<7}  {'STATUS':<8}  PATH")
        for r in sorted(rows, key=lambda r: (r["title"] or r["label"] or r["pane"]).lower()):
            shown = r["title"] or (f"[{r['label']}]" if r["label"] else "-")
            print(f"{shown:<40}  {r['agent']:<7}  {(r['name'] or '-'):<16}  {r['pane']:<7}  {r['status']:<8}  {r['cwd']}")
    elif cmd == "resolve":
        q = args[0]
        rows = live_rows()
        want = os.environ.get("AS_AGENT", "")
        if want:
            rows = [r for r in rows if r["agent"] == want]
        hits = [r for r in rows if q in (r["name"], r["pane"]) or (r["title"] and r["title"] == q)]
        if not hits:   # workspace label or the title's tail after "device/"
            hits = [r for r in rows if (r["label"] and r["label"] == q) or (r["title"] and r["title"].endswith("/" + q))]
        if len(hits) == 1:
            print(f"{hits[0]['key']}\t{hits[0]['agent']}")
            return
        if len(hits) > 1:
            print(f"ambiguous session '{q}' — matches:")
            for r in hits:
                print(f"  {r['title'] or r['label'] or '-'}  ({r['agent']}, name {r['name'] or '-'}, pane {r['pane']})")
            kinds = sorted({r["agent"] for r in hits})
            hint = f" or add --agent {kinds[0]}" if len(kinds) == len(hits) else ""
            print(f"be more specific: use the pane id{hint}.")
            sys.exit(2)
        print(f"no such herdr session: {q}")
        sys.exit(1)
    elif cmd == "whoami":
        me = os.environ.get("HERDR_PANE_ID", "")
        for r in live_rows():
            if r["pane"] == me:
                print(r["title"] or r["name"] or r["label"] or me)
                return
        if me:
            print(me)
            return
        sys.exit(1)
    elif cmd == "pane-of":
        t = args[0]
        for a in agents():
            if t in (a.get("name"), a.get("pane_id")):
                print(f"{a.get('pane_id')}\t{a.get('workspace_id')}\t{a.get('name') or ''}\t{a.get('agent')}")
                return
        for k, v in reg_load().items():
            if t in (k, v.get("pane")):
                p = panes().get(v.get("pane"))
                if p:
                    print(f"{v['pane']}\t{p.get('workspace_id')}\t\t{v.get('agent', '')}")
                    return
        sys.exit(1)
    elif cmd == "pids":
        for p in fg(args[0]):
            if p.get("pid"):
                print(p["pid"])
    elif cmd == "bridge":
        for p in fg(args[0]):
            try:
                d = json.load(open(os.path.expanduser(f"~/.claude/sessions/{p.get('pid')}.json")))
                sys.exit(0 if d.get("bridgeSessionId") else 1)
            except Exception:
                continue
        sys.exit(1)
    elif cmd == "account":
        # The signed-in claude.ai account (its change invalidates every RC chat).
        try:
            d = json.load(open(os.path.expanduser("~/.claude.json")))
            oa = d.get("oauthAccount") or {}
            print(f"{oa.get('accountUuid','')}\t{oa.get('emailAddress','')}")
        except Exception:
            print("\t")
    elif cmd == "recon-of":
        # Resolve a target (registry key | pane | live name | title) to everything
        # reconnect needs, cross-referencing the registry AND the live agent list
        # (our adopted sessions' registry key != the live derived RC name).
        t = args[0]; reg = reg_load()
        ent = key = pane = None
        if t in reg and reg[t].get("backend") != "bb":
            key, ent, pane = t, reg[t], reg[t].get("pane")
        else:
            for k, v in reg.items():
                if v.get("backend") == "bb":
                    continue  # reconnect is Remote-Control only; bb has no RC chat
                if t in (k, v.get("pane"), v.get("title")):
                    key, ent, pane = k, v, v.get("pane"); break
        la = None
        for a in agents():
            if t in (a.get("name"), a.get("pane_id")) or (pane and a.get("pane_id") == pane):
                la = a; break
        if la is None and ent is None:
            sys.exit(1)
        p = (la or {}).get("pane_id") or pane or ""
        name = key or (la or {}).get("name") or p
        uuid = ((la or {}).get("agent_session") or {}).get("value", "") or (ent or {}).get("uuid", "") or ""
        status = (la or {}).get("agent_status", "") or ""
        agent = (la or {}).get("agent", "") or (ent or {}).get("agent", "") or ""
        title = (ent or {}).get("title", "") or name
        print(f"{p}\t{name}\t{agent}\t{uuid}\t{status}\t{title}")
    elif cmd == "ws-panes":
        r = herdr("workspace", "get", args[0]) or {}
        print((r.get("workspace") or {}).get("pane_count", 0))
    elif cmd == "reg-put":
        d = reg_load(); d[args[0]] = json.loads(args[1]); reg_save(d)
    elif cmd == "reg-del":
        d = reg_load()
        for k in [k for k, v in d.items() if args[0] in (k, v.get("pane"), v.get("thread_id"))]:
            d.pop(k)
        reg_save(d)
    elif cmd == "reg-patch":
        d = reg_load()
        if args[0] in d:
            d[args[0]].update(json.loads(args[1])); reg_save(d)
    elif cmd == "reg-get":
        d = reg_load()
        if args[0] not in d:
            sys.exit(1)
        print(json.dumps(d[args[0]]))
    elif cmd == "reg-keys":
        for k in reg_load():
            print(k)
    elif cmd == "heal-plan":
        # rows: name pane uuid status agent mode   (mode: running = live agent w/o our flags,
        #                                                  gone = pane alive, agent not running)
        live = {a.get("name"): a for a in agents()}
        reg, pl = reg_load(), None
        for name, ent in reg.items():
            if ent.get("backend") == "bb":
                continue  # bb threads persist in bb's own server; heal is herdr-only
            a = live.get(name)
            if a:
                argv = fg_argv(a.get("pane_id", ""))
                if ent.get("args") and is_subseq(ent["args"], argv[1:]):
                    continue        # still running with our launch flags
                uuid = (a.get("agent_session") or {}).get("value", "") or ent.get("uuid", "")
                print(f"{name}\t{a.get('pane_id')}\t{uuid}\t{a.get('agent_status')}\t{ent.get('agent', a.get('agent'))}\trunning")
                continue
            pl = pl if pl is not None else panes()
            if ent.get("pane") in pl and not fg(ent["pane"]) and ent.get("uuid"):
                print(f"{name}\t{ent['pane']}\t{ent['uuid']}\tidle\t{ent.get('agent', '')}\tgone")
    else:
        sys.exit(f"unknown helper command {cmd}")


if __name__ == "__main__":
    main()
