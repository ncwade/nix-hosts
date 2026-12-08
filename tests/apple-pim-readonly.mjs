#!/usr/bin/env node
/**
 * End-to-end verification of the filtered apple-pim Mail + save_draft bridge
 * over mcp-proxy Streamable HTTP (`http://127.0.0.1:<port>/mcp`).
 *
 * Usage:
 *   node tests/apple-pim-readonly.mjs <mcp-proxy-bin> <node-bin> <wrapper.mjs> <server.js> [port] [--live-draft <email>]
 */

import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";

const rawArgs = process.argv.slice(2);
let liveDraftEmail = null;
const posArgs = [];
for (let i = 0; i < rawArgs.length; i++) {
  if (rawArgs[i] === "--live-draft") {
    liveDraftEmail = rawArgs[++i] ?? null;
  } else {
    posArgs.push(rawArgs[i]);
  }
}

const [mcpProxyBin, nodeBin, wrapperPath, serverPath, portArg = "18788"] = posArgs;
if (!mcpProxyBin || !nodeBin || !wrapperPath || !serverPath) {
  console.error(
    "Usage: apple-pim-readonly.mjs <mcp-proxy-bin> <node-bin> <wrapper.mjs> <server.js> [port] [--live-draft <email>]",
  );
  process.exit(2);
}

const scriptPath = join(dirname(wrapperPath), "save-draft.applescript");
const scriptSource = readFileSync(scriptPath, "utf8");
assert.equal(
  /\bsend\b/i.test(scriptSource),
  false,
  `Hard safety failure: word 'send' must never appear in ${scriptPath}`,
);

const port = Number(portArg);
const endpoint = `http://127.0.0.1:${port}/mcp`;

const proxy = spawn(
  mcpProxyBin,
  ["--host", "127.0.0.1", "--port", String(port), "--pass-environment", "--", nodeBin, wrapperPath, serverPath],
  {
    stdio: ["ignore", "pipe", "pipe"],
    env: {
      ...process.env,
      APPLE_PIM_SAVE_DRAFT_SCRIPT: scriptPath,
      APPLE_PIM_DEFAULT_FROM: "me@ncwade.com",
    },
  },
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
  assert.deepEqual(
    tools.map((t) => t.name),
    ["mail", "save_draft", "contact"],
    `expected ['mail', 'save_draft', 'contact'], got ${tools.map((t) => t.name)}`,
  );

  const mailTool = tools[0];
  assert.deepEqual(mailTool.inputSchema.properties.action.enum, [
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
      Object.prototype.hasOwnProperty.call(mailTool.inputSchema.properties, forbiddenProp),
      false,
      `forbidden property '${forbiddenProp}' should not appear in filtered mail schema`,
    );
  }

  const draftTool = tools[1];
  assert.match(draftTool.description, /never sen[dt]/i);
  assert.equal(draftTool.annotations.destructiveHint, false);
  for (const field of ["to", "cc", "bcc", "subject", "body", "from_account", "in_reply_to_id"]) {
    assert.ok(
      Object.prototype.hasOwnProperty.call(draftTool.inputSchema.properties, field),
      `save_draft schema missing '${field}'`,
    );
  }

  const contactTool = tools.find((t) => t.name === "contact");
  assert.ok(contactTool, "expected 'contact' tool in tools/list");
  assert.deepEqual(contactTool.inputSchema.properties.action.enum, [
    "list",
    "search",
    "get",
    "create",
    "update",
  ]);
  assert.equal(contactTool.annotations.destructiveHint, false);
  assert.equal(contactTool.annotations.readOnlyHint, false);
  assert.doesNotMatch(contactTool.inputSchema.properties.id.description, /delete/i);
  for (const field of [
    "id",
    "query",
    "limit",
    "name",
    "firstName",
    "lastName",
    "organization",
    "jobTitle",
    "email",
    "phone",
    "emails",
    "phones",
    "dryRun",
    "fields",
  ]) {
    assert.ok(
      Object.prototype.hasOwnProperty.call(contactTool.inputSchema.properties, field),
      `contact schema missing '${field}'`,
    );
  }
  for (const forbiddenProp of ["configDir", "profile"]) {
    assert.equal(
      Object.prototype.hasOwnProperty.call(contactTool.inputSchema.properties, forbiddenProp),
      false,
      `forbidden property '${forbiddenProp}' should not appear in filtered contact schema`,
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
    { name: "contact", arguments: { action: "delete", id: "fake-id" } },
    { name: "contact", arguments: { action: "delete", id: "fake-id", dryRun: true } },
    { name: "contact", arguments: { action: "schema" } },
    { name: "contact", arguments: { action: "groups" } },
    { name: "contact", arguments: { action: "containers" } },
    { name: "calendar", arguments: { action: "list" } },
    { name: "reminder", arguments: { action: "lists" } },
    { name: "apple-pim", arguments: { action: "status" } },
  ];

  for (const call of blockedCalls) {
    const res = await rpc("tools/call", call, nextId++);
    assert.equal(res.result.isError, true, `expected isError=true for ${JSON.stringify(call)}`);
    const payload = JSON.parse(res.result.content[0].text);
    const pattern = call.name === "mail" ? /^Blocked by read-only policy:/ : /^Blocked by (?:read-only )?policy:/;
    assert.match(payload.error, pattern);
  }

  // Verify non-mutating contact create/update dryRun calls pass through the filter.
  const dryRunContactCalls = [
    {
      name: "contact",
      arguments: {
        action: "create",
        dryRun: true,
        firstName: "Grok",
        lastName: "PIM Test",
        organization: "Test Org",
      },
      expectedAction: "create",
    },
    {
      name: "contact",
      arguments: {
        action: "update",
        dryRun: true,
        id: "fake-id",
        organization: "Updated Org",
      },
      expectedAction: "update",
    },
  ];
  for (const { name, arguments: args, expectedAction } of dryRunContactCalls) {
    const res = await rpc("tools/call", { name, arguments: args }, nextId++);
    assert.notEqual(res.result.isError, true, `unexpected error for contact dryRun ${expectedAction}`);
    const rawText = res.result.content?.[0]?.text ?? "";
    const sepIdx = rawText.indexOf("\n\n");
    const jsonText = sepIdx === -1 ? rawText : rawText.slice(sepIdx + 2);
    const parsed = JSON.parse(jsonText);
    assert.equal(parsed.dryRun, true);
    assert.equal(parsed.action, expectedAction);
  }

  // Verify save_draft input validation rejects incomplete/unsafe inputs.
  const invalidDraftCalls = [
    { name: "save_draft", arguments: { subject: "No recipients", body: "hello" } },
    { name: "save_draft", arguments: { to: ["me@ncwade.com"], body: "missing subject" } },
    { name: "save_draft", arguments: { to: ["me@ncwade.com"], subject: "bad\nsubject", body: "hi" } },
    { name: "save_draft", arguments: { to: ["bad\naddr@example.com"], subject: "hi", body: "hi" } },
  ];
  for (const call of invalidDraftCalls) {
    const res = await rpc("tools/call", call, nextId++);
    assert.equal(res.result.isError, true, `expected validation error for ${JSON.stringify(call)}`);
  }

  // Confirm an allowed read-only action passes through the filter.
  const allowedRes = await rpc("tools/call", { name: "mail", arguments: { action: "accounts" } }, nextId++);
  const allowedText = allowedRes.result.content?.[0]?.text ?? "";
  assert.doesNotMatch(allowedText, /Blocked by read-only policy:/);

  let liveResult = null;
  if (liveDraftEmail) {
    const testSubject = `[sungrave-test] Draft safety check ${Date.now()}`;
    const testBody = `Line 1 with "double quotes" and 'single quotes'\nLine 2 after newline & backslash \\`;
    const draftRes = await rpc(
      "tools/call",
      {
        name: "save_draft",
        arguments: {
          to: [liveDraftEmail],
          subject: testSubject,
          body: testBody,
          from_account: liveDraftEmail,
        },
      },
      nextId++,
    );
    assert.notEqual(
      draftRes.result.isError,
      true,
      `live save_draft failed: ${draftRes.result.content?.[0]?.text}`,
    );
    const parsedDraft = JSON.parse(draftRes.result.content[0].text);
    assert.equal(parsedDraft.saved, true);
    assert.equal(parsedDraft.sent, false);
    assert.equal(parsedDraft.subject, testSubject);
    assert.deepEqual(parsedDraft.to, [liveDraftEmail]);

    // Wait briefly for Drafts store flush, then inspect Drafts, Sent, and windows.
    await new Promise((r) => setTimeout(r, 1500));
    const verifyScript = `
      on run argv
        set subj to item 1 of argv
        tell application "Mail"
          set draftMatches to (messages of drafts mailbox whose subject is subj)
          set draftFound to (count of draftMatches) > 0
          set draftBody to ""
          if draftFound then set draftBody to (content of item -1 of draftMatches) as text
          set sentCount to 0
          repeat with acct in (every account)
            repeat with mb in (mailboxes of acct)
              if (name of mb) is "Sent Messages" or (name of mb) is "Sent" then
                try
                  set sentCount to sentCount + (count of (messages of mb whose subject is subj))
                end try
              end if
            end repeat
          end repeat
          set openWinNames to {}
          repeat with w in (every window)
            set end of openWinNames to (name of w) as text
          end repeat
          return (draftFound as text) & "|" & (sentCount as text) & "|" & (subj is in openWinNames as text) & "|" & draftBody
        end tell
      end run
    `;
    const verifyOut = execFileSync("/usr/bin/osascript", ["-e", verifyScript, testSubject], {
      encoding: "utf8",
      timeout: 15_000,
    }).trim();
    const [draftFound, sentCount, winOpen, ...bodyParts] = verifyOut.split("|");
    assert.equal(draftFound, "true", `expected draft '${testSubject}' in Mail Drafts`);
    assert.equal(sentCount, "0", `expected 0 messages with '${testSubject}' in Sent`);
    assert.equal(winOpen, "false", `compose window for '${testSubject}' was left open`);
    assert.ok(bodyParts.join("|").includes(`"double quotes"`), "draft body missing expected text");
    liveResult = { draftFound, sentCount: Number(sentCount), composeWindowOpen: winOpen, parsedDraft };
  }

  console.log(
    JSON.stringify({
      ok: true,
      exposedTools: tools.map((t) => t.name),
      allowedMailActions: mailTool.inputSchema.properties.action.enum,
      allowedContactActions: contactTool.inputSchema.properties.action.enum,
      blockedCasesVerified: blockedCalls.length,
      validationCasesVerified: invalidDraftCalls.length,
      dryRunContactCasesVerified: dryRunContactCalls.length,
      liveResult,
    }),
  );
} finally {
  proxy.kill("SIGTERM");
  await new Promise((r) => proxy.once("exit", r));
}
