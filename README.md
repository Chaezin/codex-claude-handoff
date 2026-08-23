# Codex-Claude Handoff

A local, file-based review loop that lets Codex Desktop and Claude Code challenge the same plan without hiding the conversation in background agents.

[中文说明](README.zh-CN.md)

![Illustrated Codex and Claude Code handoff sequence](docs/assets/handoff-demo.gif)

The animation is a synthetic illustration. It does not contain a recorded desktop, account, project, or conversation.

## How it works

```mermaid
flowchart LR
    A["Start a handoff"] --> B["Codex writes a proposal"]
    B --> C["Claude Code reviews it"]
    C --> D["Codex verifies and revises"]
    D --> E{"Approved?"}
    E -- "No" --> C
    E -- "Yes" --> F["Final review artifacts"]
```

## What is included

- `handoff-runner`: initializes and starts a handoff.
- `handoff-visible-codex-loop`: keeps the Codex side of the visible review moving.
- `kit/`: the PowerShell state machine used by both skills.
- `integrations/claude-code/`: three companion Claude Code skills required for the two-way loop.

The optional Codex guard skills are discovered at runtime. They are not bundled.

The visible Codex loop uses a thread heartbeat when Codex Desktop exposes its app automation tool. Claude-first task creation injects only that one local tool; remote apps and MCP tools remain isolated.

## Requirements

- Windows and PowerShell 7.
- Git.
- Codex Desktop and Codex CLI for the Codex side.
- VS Code with Claude Code for the Claude side.
- Node.js for the Codex Desktop task launcher and its protocol tests.

The Claude-first path requires Windows because it opens `codex://` links through `explorer.exe`. Other paths have not been verified as cross-platform.

## Install

Review the destinations first:

```powershell
pwsh -NoProfile -File .\scripts\install.ps1 -DryRun
pwsh -NoProfile -File .\scripts\install.ps1
```

If a target already exists, the installer stops. Re-run with `-Force` only after reviewing the target list; existing folders are moved to timestamped backups.

Verify:

```powershell
pwsh -NoProfile -File .\scripts\verify-install.ps1
```

## Quick start

From Codex Desktop, invoke:

```text
$handoff-runner
```

Or initialize directly:

```powershell
$codexHome = if ($env:CODEX_HOME) {
  $env:CODEX_HOME
} else {
  Join-Path ([Environment]::GetFolderPath("UserProfile")) ".codex"
}
$kit = if ($env:CODEX_HANDOFF_KIT) {
  $env:CODEX_HANDOFF_KIT
} else {
  Join-Path $codexHome "handoff-kit"
}

& "$kit\start-handoff.ps1" `
  -ProjectDir "D:\work\example-project" `
  -VisibleReviewMode `
  -InitializeOnly
```

If `CODEX_HOME` is unset, the installer uses the current user's `.codex` directory.

Normal failures stop with a nonzero exit or an explicit state error. The kit does not switch models automatically.

## What it does not do

- It does not modify business code by default.
- It does not upload project files.
- It does not commit or push.
- It does not start a hidden reviewer by default.
- It cannot guarantee that third-party model services do not process prompt or file content.

Handoff artifacts may contain private task text. Keep `.handoff` and `handoff-reviews` out of public repositories.

## Status language

- `submitted_verified`: a submitted message was observed.
- `dispatched_unverified`: Windows accepted the deep link; the target window was not independently confirmed.
- `manual_required`: a person must complete or verify the next visible action.

Terminal Claude verdicts are recorded atomically, archived, and followed by verified cleanup of the temporary `.handoff` directory. Active handoffs are never cleaned.

## Documentation

- [Architecture](docs/architecture.md)
- [Workflow](docs/workflow.md)
- [Privacy model](docs/privacy-model.md)
- [Verification](docs/verification.md)
- [Troubleshooting](docs/troubleshooting.md)
- [Release checklist](docs/release-checklist.md)
- [Claude Code integration](integrations/claude-code/README.md)

## Uninstall

Review the install manifest under the Codex home, then run:

```powershell
pwsh -NoProfile -File .\scripts\uninstall.ps1 -Force
```

The uninstaller removes only recorded install targets and restores backups recorded by the installer.

## License

MIT. See [LICENSE](LICENSE).
