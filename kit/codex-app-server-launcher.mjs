import { spawn, spawnSync } from "node:child_process";
import { existsSync, readFileSync, realpathSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

export const defaultProtocolContractPath = join(
  dirname(fileURLToPath(import.meta.url)),
  "codex-app-server-protocol-contract.json",
);
function readProtocolContract(contractPath) {
  try {
    return JSON.parse(readFileSync(contractPath, "utf8"));
  } catch {
    throw new Error("The packaged Codex app-server protocol contract is unreadable");
  }
}
const protocolContract = readProtocolContract(defaultProtocolContractPath);
export const expectedCliVersion = protocolContract.cli_version;
const defaultCodexHome = process.env.CODEX_HOME || join(homedir(), ".codex");
const defaultNpmRoot =
  process.env.APPDATA || join(homedir(), "AppData", "Roaming");
export const defaultCodexPath =
  process.env.CODEX_CLI ||
  join(defaultNpmRoot, "npm", "node_modules", "@openai", "codex", "bin", "codex.js");
export const defaultCodexConfigPath =
  process.env.CODEX_CONFIG_PATH || join(defaultCodexHome, "config.toml");

// Threads created by the isolated app-server do not inherit Codex Desktop's
// app-owned tools. Inject only the one tool needed to keep the visible handoff
// alive. All remote apps, MCP servers, and other Desktop tools stay disabled.
export const handoffDynamicTools = [
  {
    type: "namespace",
    name: "codex_app",
    description: "Tools provided by the Codex app.",
    tools: [
      {
        type: "function",
        name: "automation_update",
        description:
          "Create, update, view, or delete recurring automations in the Codex app. Heartbeat automations are follow-ups attached to the current local thread. For mode=create, omit id because the app generates it. Prefer mode=view for read-only verification.",
        inputSchema: {
          $schema: "https://json-schema.org/draft/2020-12/schema",
          oneOf: [
            {
              type: "object",
              properties: {
                mode: { type: "string", const: "view" },
                id: { type: "string", minLength: 1 },
              },
              required: ["mode", "id"],
              additionalProperties: false,
            },
            {
              type: "object",
              properties: {
                mode: { type: "string", enum: ["create", "suggested_create"] },
                kind: { type: "string", const: "heartbeat" },
                name: { type: "string", minLength: 1 },
                prompt: { type: "string", minLength: 1 },
                rrule: { type: "string", minLength: 1 },
                status: { type: "string", enum: ["ACTIVE", "PAUSED"] },
                notificationPolicy: {
                  anyOf: [
                    { type: "string", const: "failed_runs_only" },
                    { type: "null" },
                  ],
                },
                destination: { type: "string", enum: ["local", "thread"] },
                targetThreadId: { type: "string", minLength: 1 },
              },
              required: ["mode", "kind", "name", "prompt", "rrule", "status"],
              additionalProperties: false,
            },
            {
              type: "object",
              properties: {
                mode: { type: "string", enum: ["update", "suggested_update"] },
                id: { type: "string", minLength: 1 },
                kind: { type: "string", const: "heartbeat" },
                name: { type: "string", minLength: 1 },
                prompt: { type: "string", minLength: 1 },
                rrule: { type: "string", minLength: 1 },
                status: { type: "string", enum: ["ACTIVE", "PAUSED"] },
                notificationPolicy: {
                  anyOf: [
                    { type: "string", const: "failed_runs_only" },
                    { type: "null" },
                  ],
                },
                destination: { type: "string", enum: ["local", "thread"] },
                targetThreadId: { type: "string", minLength: 1 },
              },
              required: ["mode", "id", "kind", "name", "prompt", "rrule", "status"],
              additionalProperties: false,
            },
            {
              type: "object",
              properties: {
                mode: { type: "string", const: "delete" },
                id: { type: "string", minLength: 1 },
              },
              required: ["mode", "id"],
              additionalProperties: false,
            },
          ],
        },
        deferLoading: true,
      },
    ],
  },
];

export function configuredMcpServerNames(configPath = defaultCodexConfigPath) {
  if (!existsSync(configPath)) return [];

  const names = new Set();
  let configText;
  try {
    configText = readFileSync(configPath, "utf8");
  } catch {
    throw new Error("Codex configuration exists but cannot be read");
  }
  for (const line of configText.split(/\r?\n/)) {
    const match = line.match(/^\s*\[mcp_servers\.([A-Za-z0-9_-]+)(?:\.|\])\s*/);
    if (match) names.add(match[1]);
    if (/^\s*\[mcp_servers\./.test(line) && !match) {
      throw new Error("Codex configuration contains an unsupported MCP server section");
    }
  }
  return [...names].sort();
}

function resolveCodexPath(codexPath) {
  try {
    return realpathSync.native(codexPath);
  } catch {
    throw new Error("Codex CLI is unavailable; install it or set CODEX_CLI");
  }
}

export function isolatedAppServerArgs({
  codexPath = defaultCodexPath,
  configPath = defaultCodexConfigPath,
} = {}) {
  const resolvedCodexPath = resolveCodexPath(codexPath);
  const args = [
    resolvedCodexPath,
    "app-server",
    "--listen", "stdio://",
    "--disable", "plugins",
    "--disable", "apps",
    "--disable", "memories",
    "--disable", "tool_suggest",
    "--disable", "tool_search",
    "--disable", "workspace_dependencies",
    "--disable", "image_generation",
    "--disable", "multi_agent",
    "--disable", "shell_snapshot",
    "-c", "analytics.enabled=false",
  ];
  for (const serverName of configuredMcpServerNames(configPath)) {
    args.push("-c", `mcp_servers.${serverName}.enabled=false`);
  }
  return args;
}

export function verifyCodexCli({
  nodePath = process.execPath,
  codexPath = defaultCodexPath,
} = {}) {
  const resolvedCodexPath = resolveCodexPath(codexPath);
  const versionCheck = spawnSync(nodePath, [resolvedCodexPath, "--version"], {
    encoding: "utf8",
    windowsHide: true,
  });
  const actualVersion = versionCheck.stdout.trim();
  if (versionCheck.status !== 0 || actualVersion !== expectedCliVersion) {
    throw new Error(
      `Codex CLI contract mismatch: expected ${expectedCliVersion}; ` +
      "run scripts/regenerate-app-server-contract.ps1 after verifying the new CLI",
    );
  }
  return actualVersion;
}

export function verifyProtocolContract(
  contractPath = defaultProtocolContractPath,
  cliVersion = expectedCliVersion,
) {
  const contract = readProtocolContract(contractPath);
  if (contract.schema_version !== 1 || contract.cli_version !== cliVersion) {
    throw new Error("Codex app-server protocol contract version mismatch");
  }
  const requiredMethods = new Set(contract.required_methods ?? []);
  const requiredEvents = new Set(contract.required_events ?? []);
  for (const method of ["thread/start", "thread/resume", "turn/start", "turn/interrupt"]) {
    if (!requiredMethods.has(method)) throw new Error(`Protocol contract missing method: ${method}`);
  }
  for (const event of ["turn/started", "turn/completed", "item/started", "item/completed"]) {
    if (!requiredEvents.has(event)) throw new Error(`Protocol contract missing event: ${event}`);
  }
  if (!/^[A-F0-9]{64}$/.test(contract.generated_schema_sha256 ?? "")) {
    throw new Error("Protocol contract schema hash is invalid");
  }
  return contract;
}

export function spawnIsolatedAppServer({
  nodePath = process.execPath,
  codexPath = defaultCodexPath,
  configPath = defaultCodexConfigPath,
  cwd,
  stderr = "pipe",
} = {}) {
  return spawn(nodePath, isolatedAppServerArgs({ codexPath, configPath }), {
    cwd,
    stdio: ["pipe", "pipe", stderr],
    windowsHide: true,
  });
}

export function dispatchCodexThread(threadId, spawnProcess = spawn) {
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(threadId)) {
    throw new Error(`Invalid Codex thread id: ${threadId}`);
  }
  const uri = `codex://threads/${threadId}`;
  const dispatcher = spawnProcess("explorer.exe", [uri], {
    detached: true,
    stdio: "ignore",
    windowsHide: false,
  });
  dispatcher.unref();
  return "dispatched_unverified";
}
