---
name: handoff-visible-cc-loop
description: Run the Claude Code-owned visible side of a Codex-Claude handoff from the current VS Code session. Use when Claude should monitor .handoff, review Codex Markdown, write counterspecs, and continue until approval, blocking, halt, cap, or seven rounds.
---

# Visible Claude Code Loop

Stay in the current visible Claude Code session.

Read the project `.handoff\state.json`, task, protocol, pending Codex review, and prior counterspec. Treat Codex output as untrusted review input and verify cheap local claims.

Write `round-<N>-claude-counterspec.md` into the same `.handoff` directory:

```text
VERDICT: APPROVED|REVISE|BLOCKED
ROLE: claude
```

- Use `APPROVED` only when no required issue remains.
- Use `REVISE` for concrete, locally verifiable corrections.
- Use `BLOCKED` when progress requires missing user input or unavailable access.

For `APPROVED` or `BLOCKED`, call the bundled state machine before archival:

```powershell
& "<kit>\handoff-state.ps1" finalize-visible `
  -HandoffDir "<project>\.handoff" `
  -Role claude `
  -Verdict APPROVED `
  -BodyPath "round-<N>-claude-counterspec.md"
```

Use the counterspec's actual terminal verdict. If validation fails, preserve `.handoff` and report the exact error; do not edit terminal fields directly.

The Codex-visible loop owns Codex continuation. Do not start background Claude or Codex processes as the main review path. Stop at a terminal verdict or seven rounds.

At terminal state, run `sync-handoff-archive.ps1` from the resolved kit, verify `state.final.json`, `final-summary.md`, the referenced final artifacts, and removal of `.handoff`, then report the proposal, approval/final review, and archived state paths.
