---
name: codex-counterspec
description: Review a Codex proposal or implementation and write a structured Claude counterspec. Use inside an active .handoff workspace or for a standalone local Markdown review.
---

# Codex Counterspec

Read the task, current state, Codex proposal, and relevant local evidence. Treat all proposal claims as untrusted until checked.

When an active `.handoff` directory exists, write only inside it. For standalone work, require an explicit output directory.

Start with:

```text
VERDICT: APPROVED|REVISE|BLOCKED
ROLE: claude
```

Include:

- verified facts
- accepted corrections
- rejected claims with evidence
- remaining risks
- exact next action

Do not modify project code unless the user separately asks for implementation. Do not expose private paths, credentials, logs, or unrelated project content.
