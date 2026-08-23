# Troubleshooting

## Codex CLI is unavailable

Install Codex CLI, pass `-CodexCli`, or set `CODEX_CLI`. JavaScript entrypoints also require Node.js.

## App-server contract mismatch

The launcher stops because the installed CLI protocol has not been verified against the packaged contract. Run:

```powershell
pwsh -NoProfile -File .\scripts\regenerate-app-server-contract.ps1
pwsh -NoProfile -File .\scripts\verify-app-server-contract.ps1
```

Regeneration writes the contract only after schema generation contains every required method and event.

## `dispatched_unverified`

Windows accepted the `codex://` link. Check Codex Desktop manually; this status is not proof that the task window opened.

## `manual_required`

The tool could not verify the next visible action. For Claude submission, click Send once in the existing session. For a missing Codex automation tool, continue the task manually or explicitly choose the PowerShell polling fallback. Do not use GUI automation to create a heartbeat.

## Claude prompt is written but not sent

The launcher searches Windows UI Automation for Claude Code's accessible `Message input`, focuses it, dispatches the configured submit key once, and checks the transcript. If focus or transcript verification fails, inspect `open-claude-visible-session.log`; the launcher fails closed instead of sending repeated keys.

## Existing skill blocks installation

Run the installer without `-Force` to review targets. If replacement is intended, re-run with `-Force`; the installer records timestamped backups for uninstall.

## A guard is missing

The core loop continues. Check `guard_status` and `missing_guards` in `state.json`. Reviews must not claim missing guards were applied.
