---
name: handoff-visible-codex-loop
description: Run the Codex-owned visible side of a Codex-Claude handoff from the current Codex Desktop task. Use when Codex should monitor a project .handoff directory, review new Claude counterspecs, and continue until approved, blocked, halted, capped, or seven rounds.
---

# Visible Codex Loop

Keep the Codex side in the current visible Codex Desktop task.

Read [references/heartbeat-contract.md](references/heartbeat-contract.md) before starting or stopping monitoring.

## Inputs

Require the project or handoff path. Read:

- `.handoff\PROTOCOL.md`
- `.handoff\task.md`
- `.handoff\state.json`
- the newest unconsumed Claude counterspec
- the latest Codex review

`visible_last_claude_counterspec_file` is the Codex-owned consumed marker. If it names the newest counterspec but history lacks the matching Claude entry or a later Codex review, process it and repair state through the kit.

## Review

Discover these optional guards under `$env:CODEX_HOME\skills`:

- `agents-best-practices`
- `clean-code-guard`
- `test-guard`
- `docs-guard`

Record `guard_status` and `missing_guards` in `state.json`. Never claim a missing guard was applied.

Write the next `round-<N>-codex-review.md` with `write-handoff-artifact.ps1`:

```text
VERDICT: APPROVED|REVISE|BLOCKED|-
ROLE: codex
```

Use `VERDICT: -` when the revised proposal still needs Claude confirmation.

Register it with `submit-visible-codex-review.ps1`. Do not use background `codex exec`, open a new Claude session, or start a hidden runner unless the user explicitly chooses that fallback.

For a Claude `APPROVED` or `BLOCKED` counterspec that has not yet changed state, call `handoff-state.ps1 finalize-visible` with the exact counterspec and verdict before archival. Do not reproduce terminal writes in the skill.

Stop on `approved`, `blocked`, `halted`, `capped`, invalid state, missing required files, or the seven-round limit. At terminal state, sync and verify the archive, confirm `.handoff` was removed, pause the heartbeat, and report:

- 方案文件
- 批准/终审文件
- 状态文件

Read [references/artifact-contract.md](references/artifact-contract.md) before writing reviews.
