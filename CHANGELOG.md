# Changelog

## Unreleased

## 0.2.0 - 2026-08-22

- Added a single-tool Codex Desktop heartbeat injection for Claude-first tasks.
- Added explicit heartbeat lifecycle guidance with manual and polling fallbacks.
- Replaced coordinate-based Claude submission with accessible `Message input` focus, one-key dispatch, transcript verification, and fail-closed status.
- Added atomic Claude terminal finalization and mandatory verified `.handoff` cleanup after archival.
- Retained Claude launch diagnostics in terminal archives.
- Expanded regression coverage for terminal state, archive cleanup, prompt focus, and one-tool isolation.

## 0.1.0 - 2026-07-30

- Prepared the initial privacy-safe public package.
- Bundled two Codex skills, the PowerShell kit, and three Claude Code companion skills.
- Added install, verification, privacy, allowlist, and contract scripts.
- Added GitHub Actions checks for tests, release allowlisting, and public privacy rules.
- Added bilingual workflow diagrams and a synthetic privacy-safe demo animation.
