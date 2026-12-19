# Codex teleport — spike findings (Task 1)

**Date:** 2026-12-19. Goal: confirm, against a real `~/.codex`, that a cloned Codex rollout
(new session_id, placed in the sessions tree) is resumable, before wiring the clone paths.

## Method

- Picked a dormant rollout (`…/2026/12/03/rollout-…-01a23bd7-…cb.jsonl`), made a clone copy:
  replaced the exact 36-char session_id on every line with a fresh UUID, and on the
  `session_meta` line set `payload.session_id`/`payload.id` to the new id and rebased
  `payload.cwd` + `runtime_workspace_roots` to `/tmp/spike-codex-cwd`.
- Placed it at `~/.codex/sessions/<today>/rollout-<now-ts>-<newid>.jsonl`. **Did NOT add a
  `session_index.jsonl` row.**
- Ran `codex exec resume <newid> --skip-git-repo-check "<tiny prompt asking what the chat was about>"`.

## Findings

1. **No index row needed.** `codex exec resume <newid>` resolved the placed clone purely by
   scanning `~/.codex/sessions/` — resumed cleanly with no `session_index.jsonl` entry. Matches
   the read-only signal (help: "UUID … takes precedence if it parses"; the index is an incomplete
   name cache). → The clone paths **place the file only; no index write**.
2. **History came across.** The resumed agent correctly summarised the original conversation
   ("Reviewing T-183's concurrent R7 upload retention fix"), so the full prior context is intact
   after the id rewrite.
3. **cwd rebase is sufficient.** Codex ran with `workdir: /tmp/spike-codex-cwd` — it uses the
   **launch** cwd. Rewriting the meta `cwd`/`runtime_workspace_roots` keeps the record honest; no
   second embedded source path surfaced.
4. **Target filename:** `rollout-<ISO-ts>-<session_id>.jsonl` under `~/.codex/sessions/<Y/M/D>/`
   is accepted (date dir = today is fine).
5. **Two non-blocking notes:**
   - codex **warns** when resuming under a different model than recorded (`gpt-6.2-sol` →
     `gpt-6.3-astra`) but resumes anyway — teleport need not carry the codex model.
   - Outside a git repo codex needs `--skip-git-repo-check`; irrelevant for teleport because
     landing goes through `agent-sessions spawn`, which pre-trusts the target folder (usually a
     repo). No teleport change required. (`codex exec fork <id>` exists as a native clone-on-same-
     machine, but teleport ships the rollout + rewrites the id, which is simpler cross-machine.)

## Conclusion

Tasks 4/5 implement clone as: rewrite id + rebase meta cwd (Task 2 transform) → place under
`~/.codex/sessions/<Y/M/D>/rollout-<ts>-<newid>.jsonl` → land via `spawn --agent codex --resume
<newid>`. No index manipulation. Migrate = ship byte-identical (same id).
