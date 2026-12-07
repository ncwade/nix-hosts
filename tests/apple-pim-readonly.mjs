#!/usr/bin/env node
/**
 * End-to-end verification of the read-only apple-pim Mail bridge over
 * mcp-proxy Streamable HTTP (`http://127.0.0.1:<port>/mcp`).
 *
 * Usage:
 *   node tests/apple-pim-readonly.mjs <mcp-proxy-bin> <node-bin> <wrapper.mjs> <server.js> [port]
 */

import assert from "node:assert/strict";
import { spawn } from "node:child_process";

const [mcpProxyBin, nodeBin, wrapperPath, serverPath, portArg = "18788"] = process.argv.slice(2);
if (!mcpProxyBin || !nodeBin || !wrapperPath || !serverPath) {
  console.error("Usage: apple-pim-readonly.mjs <mcp-proxy-bin> <node-bin> <wrapper.mjs> <server.js> [port]");
  process.exit(2);
}

const port = Number(portArg);
const endpoint = `http://127.0.0.1:${port}/mcp`;

const proxy = spawn(
  mcpProxyBin,
  ["--host", "127.0.0.1", "--port", String(port), "--pass-environment", "--", nodeBin, wrapperPath, serverPath],
  { stdio: ["ignore", "pipe", "pipe"], env: process.env },
);

let stderrBuf = "";
proxy.stderr.on("data", (d) => {
  stderrBuf += d.toString();
});
proxy.stdout.on("data", () => {});

async function waitForReady() {
  for (let i = 0; i < 60; i++) {
    try {
      const res = await fetch(`http://127.0.0.1:${port}/status`);
      if (res.ok) return;
    } catch {}
    await new Promise((r) => setTimeout(r, 150));
  }
  throw new Error(`mcp-proxy did not become ready on port ${port}. stderr:\n${stderrBuf}`);
}

let sessionId = null;

async function rpc(method, params, id) {
  const headers = {
    "Content-Type": "application/json",
    Accept: "application/json, text/event-stream",
  };
  if (sessionId) headers["mcp-session-id"] = sessionId;
  const body = { jsonrpc: "2.0", method };
  if (params !== undefined) body.params = params;
  if (id !== undefined) body.id = id;

  const res = await fetch(endpoint, {
    method: "POST",
    headers,
    body: JSON.stringify(body),
  });
  const sid = res.headers.get("mcp-session-id");
  if (sid) sessionId = sid;
  const text = await res.text();
  if (!res.ok) {
    throw new Error(`HTTP ${res.status} for ${method}: ${text}`);
  }
  return text ? JSON.parse(text) : null;
}

try {
  await waitForReady();

  const initRes = await rpc(
    "initialize",
    {
      protocolVersion: "2025-03-26",
      capabilities: {},
      clientInfo: { name: "sungrave-test", version: "1.0" },
    },
    1,
  );
  assert.equal(initRes.result.serverInfo.name, "apple-pim");
  assert.ok(sessionId, "expected mcp-session-id header from initialize");

  await rpc("notifications/initialized", {});

  const listRes = await rpc("tools/list", {}, 2);
  const tools = listRes.result.tools;
  assert.equal(tools.length, 1, `expected exactly 1 tool, got ${tools.map((t) => t.name)}`);
  assert.equal(tools[0].name, "mail");
  assert.deepEqual(tools[0].inputSchema.properties.action.enum, [
    "accounts",
    "mailboxes",
    "messages",
    "get",
    "search",
    "auth_check",
  ]);
  for (const forbiddenProp of [
    "ids",
    "read",
    "flagged",
    "junk",
    "toMailbox",
    "toAccount",
    "to",
    "subject",
    "body",
    "cc",
    "bcc",
    "from",
    "attachment",
    "index",
    "destDir",
    "trustedSenders",
    "dryRun",
  ]) {
    assert.equal(
      Object.prototype.hasOwnProperty.call(tools[0].inputSchema.properties, forbiddenProp),
      false,
      `forbidden property '${forbiddenProp}' should not appear in filtered mail schema`,
    );
  }

  let nextId = 10;
  const blockedCalls = [
    { name: "mail", arguments: { action: "send", to: ["a@b.com"], subject: "x", body: "y" } },
    { name: "mail", arguments: { action: "send", dryRun: true, to: ["a@b.com"], subject: "x", body: "y" } },
    { name: "mail", arguments: { action: "reply", id: "1", body: "y" } },
    { name: "mail", arguments: { action: "move", id: "1", toMailbox: "Trash" } },
    { name: "mail", arguments: { action: "delete", id: "1" } },
    { name: "mail", arguments: { action: "update", id: "1", read: true } },
    { name: "mail", arguments: { action: "batch_update", ids: ["1"], read: true } },
    { name: "mail", arguments: { action: "batch_delete", ids: ["1"] } },
    { name: "mail", arguments: { action: "save_attachment", id: "1" } },
    { name: "mail", arguments: { action: "schema" } },
    { name: "mail", arguments: { action: "auth_check", id: "1", trustedSenders: "/etc/passwd" } },
    { name: "calendar", arguments: { action: "list" } },
    { name: "reminder", arguments: { action: "lists" } },
    { name: "contact", arguments: { action: "list" } },
    { name: "apple-pim", arguments: { action: "status" } },
  ];

  for (const call of blockedCalls) {
    const res = await rpc("tools/call", call, nextId++);
    assert.equal(res.result.isError, true, `expected isError=true for ${JSON.stringify(call)}`);
    const payload = JSON.parse(res.result.content[0].text);
    assert.match(payload.error, /^Blocked by read-only policy:/);
  }

  // Confirm an allowed read-only action passes through the filter (may succeed or fail
  // depending on host TCC/Mail.app state, but must NOT be rejected by the read-only policy).
  const allowedRes = await rpc("tools/call", { name: "mail", arguments: { action: "accounts" } }, nextId++);
  const allowedText = allowedRes.result.content?.[0]?.text ?? "";
  assert.doesNotMatch(allowedText, /Blocked by read-only policy:/);

  console.log(
    JSON.stringify({
      ok: true,
      exposedTools: tools.map((t) => t.name),
      allowedMailActions: tools[0].inputSchema.properties.action.enum,
      blockedCasesVerified: blockedCalls.length,
    }),
  );
} finally {
  proxy.kill("SIGTERM");
  await new Promise((r) => proxy.once("exit", r));
}
