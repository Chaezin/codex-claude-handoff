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

The tool could not verify the next visible action. Follow the printed instruction in the existing client session.

## Existing skill blocks installation

Run the installer without `-Force` to review targets. If replacement is intended, re-run with `-Force`; the installer records timestamped backups for uninstall.

## A guard is missing

The core loop continues. Check `guard_status` and `missing_guards` in `state.json`. Reviews must not claim missing guards were applied.
