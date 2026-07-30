# Claude Code integration

These skills are installed under the Claude home, separate from the two Codex skills:

- `handoff-runner`: Claude-first entrypoint.
- `handoff-visible-cc-loop`: visible Claude-side continuation.
- `codex-counterspec`: structured review artifact writer.

The Claude and Codex `handoff-runner` folders share a name because each belongs to a different host and has a different role. `scripts/install.ps1` routes them to separate homes.
