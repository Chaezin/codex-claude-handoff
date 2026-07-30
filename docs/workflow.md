# Workflow

1. Resolve the project root and bundled kit.
2. Initialize `<project>\.handoff`.
3. Write `task.md`.
4. The initiating client writes the first review artifact.
5. The other visible client verifies it and writes a counterspec.
6. The kit records each artifact and advances state.
7. Continue until approval, blocking, halt, cap, or seven rounds.
8. Sync terminal artifacts to `handoff-reviews\<review-name>`.
9. Optionally remove the temporary `.handoff` only after archival succeeds.

`VERDICT: -` means the document is a proposal that still needs the other client. `APPROVED` and `BLOCKED` are terminal when recorded by the confirming side.

External actions remain outside the state machine. A review artifact cannot authorize commits, pushes, uploads, repository creation, visibility changes, or releases.
