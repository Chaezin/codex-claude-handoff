# Verification

Run from the repository root:

```powershell
pwsh -NoProfile -File .\kit\tests\run-handoff-tests.ps1
node --test .\kit\tests\codex-app-server-launcher.test.mjs
pwsh -NoProfile -File .\kit\tests\path-portability.test.ps1
pwsh -NoProfile -File .\kit\tests\privacy-scan.test.ps1
pwsh -NoProfile -File .\kit\tests\clean-room.test.ps1
pwsh -NoProfile -File .\scripts\compare-release-allowlist.ps1 -Root .
pwsh -NoProfile -File .\scripts\privacy-scan.ps1 -Root .
```

For a release, set `HANDOFF_PRIVATE_DENYLIST` to a file outside the repository and add `-ReleaseMode`.

The Node contract tests check isolation arguments, the one-tool heartbeat injection, missing configuration behavior, sanitized path errors, deep-link validation, and contract consistency. The PowerShell suite covers state transitions, atomic Claude terminal finalization, visible-loop ownership, archival, prompt-focus regression, and cleanup.

Generate a ZIP only after the source scan passes. Extract it into a different directory, then repeat allowlist and privacy scans against the extracted copy.

GitHub Actions repeats the portable test suite on every pull request and every push to `main`. Its privacy check runs against a tracked release snapshot, so repository metadata is not scanned as package content. The hosted runner does not install Codex CLI, so live CLI contract verification remains a local release check. The private release denylist also remains local and is still required for a release scan.
