# Handoff Artifact Contract

Use this reference before starting or finalizing a local Codex-Claude handoff.

## Required local artifacts

During the run, `.handoff` remains the temporary state directory:

- `task.md`: objective, constraints, and acceptance criteria.
- `state.json`: the single state source. Do not invent a second schema.
- `*-codex-review.md`: Codex proposal, evidence, and review package.
- `*claude-counterspec*.md`: Claude Code review, approval, or blocking file.

For user-facing review storage, mirror these files into:

```text
<project>\handoff-reviews\<review-name>\
```

When the run reaches a terminal status, the kit must first write `state.final.json` and `final-summary.md` into that run's independent archive folder, then remove the temporary `.handoff` directory. Never delete an active `.handoff`.

## Final report contract

The user-facing final report must name:

- `方案文件`: the final or latest proposal/review Markdown.
- `批准/终审文件`: the approving or blocking counterspec Markdown when present.
- `状态文件`: `<project>\.handoff\state.json` while active, or `<project>\handoff-reviews\<review-name>\state.final.json` after final cleanup.

Do not report only terminal words such as `approved`, `blocked`, `halted`, or
`capped`. The user needs the file that contains the actual decision.

## Failure report contract

When blocked, say:

- Which file or field is missing or inconsistent.
- Which command or validation was run.
- Whether project source files were modified.
- What action is needed from the user.
