# Privacy model

The kit is local-first, but its Markdown artifacts can contain project details supplied to either model client.

## Kept local by this repository

- `.handoff` runtime state
- round reviews and counterspecs
- terminal archives under `handoff-reviews`
- install backups and the local install manifest

These paths are ignored by the repository rules and rejected by the privacy scanner when tracked.

## Data sent to model clients

The visible clients may read the task, state, reviews, and files the user authorizes. The repository cannot control how third-party services process that content. Do not place credentials or unnecessary private data in `task.md`.

## MCP isolation

The task-creation launcher reads MCP section names from the local Codex configuration so it can disable those servers for the isolated seed turn. Names are placed only in process arguments. The kit must not write them to `.handoff`, state, archives, logs, or reviews. Errors report no server names.

The isolated task receives one local dynamic tool, `codex_app.automation_update`, for its thread heartbeat. No remote app or MCP tool is re-enabled by this injection.

## Publication scan

`scripts/privacy-scan.ps1` checks personal paths, emails, remote URLs, credential shapes, runtime folders, nested Git repositories, links, reparse points, and large files. Release mode also requires a private denylist stored outside the repository:

```powershell
$env:HANDOFF_PRIVATE_DENYLIST = "D:\private\handoff-denylist.txt"
pwsh -NoProfile -File .\scripts\privacy-scan.ps1 -Root . -ReleaseMode
```

The report prints rule IDs, counts, and file paths. It does not print matched private text.
