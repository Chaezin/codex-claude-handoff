# Architecture

```text
Codex Desktop                    Claude Code
      |                               |
      | review Markdown               | counterspec Markdown
      +----------- .handoff ----------+
                       |
                 PowerShell kit
              validates and advances
```

The two model clients propose and review. The kit owns file validation, state transitions, round limits, terminal status, and archival.

`state.json` is the single machine-readable state source. `kit/state-schema.json` describes required fields. Review artifacts remain readable Markdown.

The visible loops are intentionally client-owned. The PowerShell polling runner is a fallback and must be explicitly selected.

The Codex Desktop task launcher starts an isolated app-server only to create a visible task. It disables plugins, remote apps, memories, tool discovery, workspace dependencies, image generation, multi-agent behavior, shell snapshots, analytics, and configured MCP servers. It injects exactly one local Desktop tool, `codex_app.automation_update`, so the created task can own its handoff heartbeat. The actual review happens later in Codex Desktop.
