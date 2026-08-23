---
name: handoff-runner
description: Start or continue the Claude Code side of the local Codex-Claude handoff. Use when the user asks Claude Code to initialize a .handoff workspace, write the first counterspec, or create a visible Codex Desktop review task.
---

# Handoff Runner for Claude Code

Use the bundled kit; do not reproduce its state machine.

Resolve the kit from `CODEX_HANDOFF_KIT`, then `$env:CODEX_HOME\handoff-kit`, then the repository `kit` directory. Require Windows for the Claude-first path because visible Codex task dispatch uses `explorer.exe`.

## Claude-first flow

1. Initialize:

   ```powershell
   & "<kit>\start-handoff.ps1" -ProjectDir "<project>" -Initiator claude -InitializeOnly
   ```

2. Read `.handoff\PROTOCOL.md`, `task.md`, and `state.json`.
3. Write `round-1-claude-counterspec.md` with `write-handoff-artifact.ps1`.
4. Register the artifact through `handoff-state.ps1`.
5. Create or reuse a visible Codex Desktop task:

   ```powershell
   & "<kit>\open-codex-desktop-task.ps1" `
     -ProjectDir "<project>" `
     -CodexProjectDir "<workspace>"
   ```

6. Continue with `$handoff-visible-cc-loop`.

The task creator injects only `codex_app.automation_update`, allowing the visible Codex task to own its heartbeat while remote apps, MCP servers, and other Desktop tools remain disabled during task creation.

If dispatch returns `dispatched_unverified`, say that Windows accepted the deep link but the Codex window was not independently confirmed.

## Safety

- Do not run a headless Codex review and call it Codex Desktop.
- Do not modify global Codex or Claude configuration.
- Do not upload handoff artifacts.
- Warn that visible task submission may use the clipboard and window focus.
- Stop when required files, Codex Desktop, or user permission are unavailable.
