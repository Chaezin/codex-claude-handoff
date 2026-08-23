# Codex Desktop Heartbeat Contract

Use this reference only when starting, inspecting, or stopping the visible Codex monitoring loop.

## Active handoff

Read `state.json` first. For `status=active`, inspect automations attached to the current Codex task and reuse the matching handoff heartbeat when one exists. Otherwise create exactly one heartbeat:

- kind: `heartbeat`
- interval: every 5 minutes, unless the user requested another interval
- destination: the current thread
- prompt: invoke `$handoff-visible-codex-loop` with the absolute project path
- notifications: failed runs only

Use the available Codex app automation tool. Do not search the GUI, use computer control, or write automation configuration files. If the tool is unavailable, record `manual_required` and stop automatic monitoring. Manual re-invocation and the explicitly selected PowerShell polling runner are valid fallbacks.

The heartbeat prompt must read `.handoff\state.json`, remain quiet when no unconsumed Claude counterspec exists, and continue in the same Codex task when a new counterspec appears.

## Terminal handoff

Do not create a heartbeat for `approved`, `blocked`, `capped`, or `halted` state. Archive and verify terminal artifacts first. Pause the existing heartbeat only after archival succeeds and `.handoff` has been removed. Preserve it for diagnosis if finalization fails.

Prefer pausing over deleting. Delete only when the user explicitly requests deletion.
