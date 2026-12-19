import teleport


def test_encode_cwd_lossy_matches_claude():
    assert teleport.encode_cwd("/Users/x/dev/ai-auth_lib.v2") == "-Users-x-dev-ai-auth-lib-v2"


def test_detect_cwd_prefers_last_encoding_match():
    enc = teleport.encode_cwd("/home/u/p")
    lines = ['{"cwd":"/old/path"}', '{"cwd":"/home/u/p"}', '{"cwd":"/tmp/wander"}']
    assert teleport.detect_cwd(lines, enc) == "/home/u/p"


def test_detect_model_skips_synthetic():
    lines = ['{"type":"assistant","message":{"model":"claude-opus-4-8"}}',
             '{"type":"assistant","message":{"model":"<synthetic>"}}']
    assert teleport.detect_model(lines) == "claude-opus-4-8"


def test_rewrite_clone_strips_all_bridge_forms_and_replaces_uuid():
    old, new = "11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"
    lines = [
        f'{{"type":"bridge-session","sessionId":"{old}"}}',
        '{"type":"system","subtype":"bridge_status"}',
        f'{{"type":"user","sessionId":"{old}","bridgeSessionId":"abc"}}',
        f'plain {old} not json',
    ]
    out, kept, dropped = teleport.rewrite_clone(lines, old, new)
    body = "".join(out)
    assert dropped == 2 and kept == 2
    assert old not in body and new in body
    assert "bridgeSessionId" not in body
    assert "plain 22222222-2222-2222-2222-222222222222 not json" in body


def test_rewrite_clone_is_not_run_for_migrate_is_caller_choice():
    lines = ['{"type":"user","sessionId":"keepme"}']
    out, kept, dropped = teleport.rewrite_clone(lines, "unused", "unused")
    assert kept == 1 and dropped == 0


def test_is_worktree_cwd():
    assert teleport.is_worktree_cwd("/home/u/p/.claude/worktrees/wt-1")
    assert not teleport.is_worktree_cwd("/home/u/p")


def test_codex_clone_replaces_session_id_everywhere_but_not_turn_ids():
    old="01a27fb7-5e19-7092-8a90-75a5e767d805"; new="01b00000-0000-7000-8000-000000000000"
    turn="01a27fb7-63ff-70d3-b8a2-14d9fc1122bd"   # shares prefix, distinct id
    meta='{"type":"session_meta","payload":{"session_id":"%s","id":"%s","cwd":"/old","runtime_workspace_roots":["/old"]}}'%(old,old)
    ev='{"type":"event_msg","payload":{"turn_id":"%s","session_id":"%s"}}'%(turn,old)
    out,kept=teleport.rewrite_clone_codex([meta,ev], old, new, "/new")
    import json
    m=json.loads(out[0]); e=json.loads(out[1])
    assert m["payload"]["session_id"]==new and m["payload"]["id"]==new
    assert m["payload"]["cwd"]=="/new" and m["payload"]["runtime_workspace_roots"]==["/new"]
    assert e["payload"]["turn_id"]==turn        # distinct turn id untouched
    assert e["payload"]["session_id"]==new
    assert kept==2


def test_codex_clone_without_new_cwd_keeps_meta_cwd():
    old="01a27fb7-5e19-7092-8a90-75a5e767d805"; new="01b00000-0000-7000-8000-000000000000"
    meta='{"type":"session_meta","payload":{"session_id":"%s","id":"%s","cwd":"/old","runtime_workspace_roots":["/old"]}}'%(old,old)
    out,_=teleport.rewrite_clone_codex([meta], old, new, None)
    import json; m=json.loads(out[0])
    assert m["payload"]["cwd"]=="/old"


def test_detect_codex_cwd():
    meta='{"type":"session_meta","payload":{"session_id":"x","cwd":"/home/u/p","runtime_workspace_roots":["/home/u/p"]}}'
    assert teleport.detect_codex_cwd([meta])=="/home/u/p"


def test_codex_clone_rebases_turn_context_cwd_too():
    import json
    old="01a27fb7-5e19-7092-8a90-75a5e767d805"; new="01b00000-0000-7000-8000-000000000000"
    turn="01a27fb7-63ff-70d3-b8a2-14d9fc1122bd"
    meta='{"type":"session_meta","payload":{"session_id":"%s","id":"%s","cwd":"/old","runtime_workspace_roots":["/old"]}}'%(old,old)
    tc='{"type":"turn_context","payload":{"turn_id":"%s","cwd":"/old","workdir":"/old"}}'%turn
    out,_=teleport.rewrite_clone_codex([meta,tc], old, new, "/new")
    m=json.loads(out[0]); t=json.loads(out[1])
    assert m["payload"]["cwd"]=="/new"
    assert t["payload"]["cwd"]=="/new" and t["payload"]["workdir"]=="/new"
    assert t["payload"]["turn_id"]==turn
    out,_=teleport.rewrite_clone_codex([meta,tc], old, new, None)
    assert json.loads(out[1])["payload"]["cwd"]=="/old"
