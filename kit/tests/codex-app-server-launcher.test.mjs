import assert from "node:assert/strict";
import { mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import {
  configuredMcpServerNames,
  dispatchCodexThread,
  expectedCliVersion,
  handoffDynamicTools,
  isolatedAppServerArgs,
  verifyProtocolContract,
} from "../codex-app-server-launcher.mjs";

test("desktop task receives only the handoff heartbeat tool", () => {
  assert.equal(handoffDynamicTools.length, 1);
  const [namespace] = handoffDynamicTools;
  assert.equal(namespace.type, "namespace");
  assert.equal(namespace.name, "codex_app");
  assert.equal(namespace.tools.length, 1);
  assert.equal(namespace.tools[0].type, "function");
  assert.equal(namespace.tools[0].name, "automation_update");
  assert.equal(namespace.tools[0].deferLoading, true);
  assert.equal(namespace.tools[0].inputSchema.oneOf.length, 4);
});

test("launcher disables every configured MCP server and isolation feature", (t) => {
  const temporaryDir = mkdtempSync(join(tmpdir(), "codex-app-server-launcher-"));
  t.after(() => rmSync(temporaryDir, { recursive: true, force: true }));
  const configPath = join(temporaryDir, "config.toml");
  writeFileSync(configPath, [
    "[mcp_servers.alpha]",
    "url = \"https://example.invalid\"",
    "[mcp_servers.alpha.env]",
    "TOKEN = \"not-read-by-test\"",
    "[mcp_servers.beta]",
    "command = \"fake\"",
    "",
  ].join("\n"), "utf8");

  assert.deepEqual(configuredMcpServerNames(configPath), ["alpha", "beta"]);
  const args = isolatedAppServerArgs({
    codexPath: process.execPath,
    configPath,
  });
  const joined = args.join(" ");
  assert.match(joined, /--disable plugins/);
  assert.match(joined, /analytics\.enabled=false/);
  assert.match(joined, /mcp_servers\.alpha\.enabled=false/);
  assert.match(joined, /mcp_servers\.beta\.enabled=false/);
  assert.doesNotMatch(joined, /mcp_servers\.env\.enabled=false/);
  assert.deepEqual(readdirSync(temporaryDir), ["config.toml"]);
});

test("missing Codex configuration means there are no MCP servers to disable", (t) => {
  const temporaryDir = mkdtempSync(join(tmpdir(), "codex-app-server-launcher-"));
  t.after(() => rmSync(temporaryDir, { recursive: true, force: true }));
  const missingConfig = join(temporaryDir, "missing-config.toml");

  assert.deepEqual(configuredMcpServerNames(missingConfig), []);
  const args = isolatedAppServerArgs({
    codexPath: process.execPath,
    configPath: missingConfig,
  });
  assert.equal(args.some((arg) => arg.startsWith("mcp_servers.")), false);
});

test("malformed MCP section fails without exposing its name", (t) => {
  const temporaryDir = mkdtempSync(join(tmpdir(), "codex-app-server-launcher-"));
  t.after(() => rmSync(temporaryDir, { recursive: true, force: true }));
  const configPath = join(temporaryDir, "config.toml");
  writeFileSync(configPath, "[mcp_servers.private name]\n", "utf8");

  assert.throws(
    () => configuredMcpServerNames(configPath),
    (error) =>
      /unsupported MCP server section/.test(error.message) &&
      !error.message.includes("private"),
  );
});

test("missing Codex CLI error does not expose the requested path", () => {
  const privatePath = join(tmpdir(), "private-user", "missing-codex.js");
  assert.throws(
    () => isolatedAppServerArgs({ codexPath: privatePath }),
    (error) =>
      /Codex CLI is unavailable/.test(error.message) &&
      !error.message.includes(privatePath),
  );
});

test("desktop dispatcher uses the exact Codex thread URI", () => {
  const calls = [];
  const fakeSpawn = (command, args, options) => {
    calls.push({ command, args, options });
    return { unref() {} };
  };
  const status = dispatchCodexThread(
    "019f8d29-2015-7583-ba80-55e1fb09e19d",
    fakeSpawn,
  );
  assert.equal(status, "dispatched_unverified");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].command, "explorer.exe");
  assert.deepEqual(calls[0].args, [
    "codex://threads/019f8d29-2015-7583-ba80-55e1fb09e19d",
  ]);
  assert.equal(calls[0].options.detached, true);
});

test("desktop dispatcher rejects an invalid thread id", () => {
  assert.throws(
    () => dispatchCodexThread("not-a-thread", () => {
      throw new Error("must not spawn");
    }),
    /Invalid Codex thread id/,
  );
});

test("packaged protocol contract is bound to the verified CLI version", () => {
  const contract = verifyProtocolContract();
  assert.equal(contract.cli_version, expectedCliVersion);
  assert.match(contract.generated_schema_sha256, /^[A-F0-9]{64}$/);
  assert.ok(contract.required_methods.includes("thread/resume"));
  assert.ok(contract.required_events.includes("turn/completed"));
});
