# Visible Handoff Artifact Contract

Use this reference when the Codex-owned visible loop reaches a terminal state or
finds inconsistent `.handoff` state.

## Terminal report

Always report:

- `方案文件`: latest Codex review/proposal, usually
  `state.json.visible_last_codex_review_file`.
- `批准/终审文件`: approving or blocking Claude counterspec, usually
  `state.json.visible_final_review_file`, or the latest counterspec if the state
  field is missing.
- `状态文件`: `<project>\.handoff\state.json`.

If the decisive proposal is in a Claude counterspec rather than a Codex review,
say so directly.

## Inconsistent state

When the state is inconsistent:

- Do not repair by inventing new schema fields.
- Prefer `BLOCKED` with exact file and field names.
- Preserve `visible_last_claude_counterspec_file` as a Codex-consumed marker.
- Verify whether a later Codex review exists before deciding that a counterspec
  was already processed.
