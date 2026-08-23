// Create a real, user-visible Codex Desktop task for a handoff round.
//
// Why a seeding turn is required:
//   `thread/start` returns a thread id and a rollout path, but the rollout file
//   is NOT written until the first turn completes. An unseeded thread does not
//   exist on disk, so Codex Desktop cannot list or deep-link it.
//   Verified 2026-07-26: thread 019fa22c (no turn) -> no rollout file, invisible;
//   thread 019fa237 (one turn) -> rollout persisted, deep link opened it.
//
// The seeding turn runs on the isolated app-server and must stay trivial. The
// real review is performed later by the full Codex Desktop client in this same
// thread, which owns memories, skills and MCP.
//
// Output (stdout, one per line):
//   THREAD_ID <uuid>
//   ROLLOUT <path>
//   SEED_TURN_DONE | SEED_ERROR <message>

import {
  handoffDynamicTools,
  spawnIsolatedAppServer,
} from "./codex-app-server-launcher.mjs";

const cwd = process.argv[2];
if (!cwd) {
  console.log("SEED_ERROR missing cwd argument");
  process.exit(1);
}

const seedText =
  process.argv[3] ||
  "本线程用于 Codex-Claude handoff 互审。请只回复 READY，不要读取文件，不要执行任何其它操作。后续复核指令会发送到本线程。";

const model = process.argv[4] || process.env.CODEX_MODEL || "";

const proc = spawnIsolatedAppServer({ cwd, stderr: "ignore" });
let buf = "";
let nextId = 1;
const pending = new Map();
let signalTurnDone = null;

proc.stdout.on("data", (chunk) => {
  buf += chunk.toString("utf8");
  let idx;
  while ((idx = buf.indexOf("\n")) >= 0) {
    const line = buf.slice(0, idx).trim();
    buf = buf.slice(idx + 1);
    if (!line) continue;
    let msg;
    try {
      msg = JSON.parse(line);
    } catch {
      continue;
    }
    if (msg.id !== undefined && pending.has(msg.id)) {
      const { resolve, reject } = pending.get(msg.id);
      pending.delete(msg.id);
      msg.error ? reject(new Error(JSON.stringify(msg.error))) : resolve(msg.result);
    }
    if (msg.method === "turn/completed" && signalTurnDone) signalTurnDone();
  }
});

function request(method, params, timeoutMs = 120000) {
  const id = nextId++;
  proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
  return new Promise((resolve, reject) => {
    pending.set(id, { resolve, reject });
    setTimeout(() => {
      if (pending.delete(id)) reject(new Error(`timeout: ${method}`));
    }, timeoutMs);
  });
}

try {
  await request("initialize", {
    clientInfo: { name: "handoff-desktop-task-creator", title: "Handoff Desktop Task Creator", version: "1.0.0" },
    capabilities: { experimentalApi: true },
  });
  proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "initialized" }) + "\n");

  // cwd decides the Codex Desktop sidebar grouping.
  const threadStartParams = {
    cwd,
    dynamicTools: handoffDynamicTools,
    approvalPolicy: "never",
    permissions: ":read-only",
    ephemeral: false,
  };
  if (model) threadStartParams.model = model;
  const started = await request("thread/start", threadStartParams);

  console.log("THREAD_ID " + started.thread.id);
  console.log("ROLLOUT " + started.thread.path);

  const completed = new Promise((resolve) => {
    signalTurnDone = resolve;
  });
  const turnStartParams = {
    threadId: started.thread.id,
    input: [{ type: "text", text: seedText }],
    approvalPolicy: "never",
    permissions: ":read-only",
  };
  if (model) turnStartParams.model = model;
  await request("turn/start", turnStartParams);
  await Promise.race([completed, new Promise((r) => setTimeout(r, 90000))]);
  console.log("SEED_TURN_DONE");
} catch (error) {
  console.log("SEED_ERROR " + error.message);
  process.exitCode = 1;
} finally {
  proc.kill();
}
