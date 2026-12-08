#!/usr/bin/env node
/**
 * Live Contacts smoke test against the running apple-pim MCP bridge.
 *
 * Lists contacts, verifies `delete` is blocked, creates a clearly named test
 * contact ("Grok PIM Test"), searches for it, updates it, and fetches it back
 * to confirm the update persisted.
 *
 * Usage:
 *   node tests/apple-pim-contacts.mjs [endpoint-url]
 *
 * Defaults to http://127.0.0.1:8788/mcp (or pass https://pim.tailf3d82.ts.net/mcp).
 */

import assert from "node:assert/strict";

const endpoint = process.argv[2] || "http://127.0.0.1:8788/mcp";
const TEST_FIRST_NAME = "Grok";
const TEST_LAST_NAME = "PIM Test";
const TEST_FULL_NAME = `${TEST_FIRST_NAME} ${TEST_LAST_NAME}`;
const INITIAL_ORG = "Grok PIM Test (initial)";
const UPDATED_ORG = "Grok PIM Test (updated)";
const UPDATED_TITLE = "MCP Contacts smoke test";

let sessionId = null;

function parseMcpHttpBody(contentType, text) {
  if (!text) return null;
  if (contentType && contentType.includes("text/event-stream")) {
    const events = [];
    for (const line of text.split(/\r?\n/)) {
      if (line.startsWith("data:")) {
        const data = line.slice(5).trim();
        if (data && data !== "[DONE]") {
          events.push(JSON.parse(data));
        }
      }
    }
    if (events.length === 0) {
      throw new Error(`Empty SSE response body: ${text}`);
    }
    return events[events.length - 1];
  }
  return JSON.parse(text);
}

function parseToolText(res) {
  const rawText = res?.result?.content?.[0]?.text ?? "";
  if (!rawText) {
    throw new Error(`Empty tool response: ${JSON.stringify(res)}`);
  }
  if (rawText.startsWith("Data between ")) {
    const sepIdx = rawText.indexOf("\n\n");
    if (sepIdx !== -1) {
      return JSON.parse(rawText.slice(sepIdx + 2));
    }
  }
  return JSON.parse(rawText);
}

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
  return parseMcpHttpBody(res.headers.get("content-type") || "", text);
}

const initRes = await rpc(
  "initialize",
  {
    protocolVersion: "2025-03-26",
    capabilities: {},
    clientInfo: { name: "sungrave-contacts-test", version: "1.0" },
  },
  1,
);
assert.equal(initRes.result.serverInfo.name, "apple-pim");
assert.ok(sessionId, "expected mcp-session-id header from initialize");

await rpc("notifications/initialized", {});

const listToolsRes = await rpc("tools/list", {}, 2);
const tools = listToolsRes.result.tools;
assert.deepEqual(
  tools.map((t) => t.name),
  ["mail", "save_draft", "contact"],
  `expected ['mail', 'save_draft', 'contact'], got ${tools.map((t) => t.name)}`,
);

const contactTool = tools.find((t) => t.name === "contact");
assert.deepEqual(contactTool.inputSchema.properties.action.enum, [
  "list",
  "search",
  "get",
  "create",
  "update",
]);

let nextId = 10;

// Verify delete remains blocked at the wrapper layer.
const deleteBlockedRes = await rpc(
  "tools/call",
  { name: "contact", arguments: { action: "delete", id: "nonexistent-id" } },
  nextId++,
);
assert.equal(deleteBlockedRes.result.isError, true, "expected contact delete to be blocked");
const deleteBlockedPayload = parseToolText(deleteBlockedRes);
assert.match(deleteBlockedPayload.error, /^Blocked by policy:/);

// 1. List existing contacts.
const listRes = await rpc(
  "tools/call",
  { name: "contact", arguments: { action: "list", limit: 5 } },
  nextId++,
);
assert.notEqual(
  listRes.result.isError,
  true,
  `contact list failed: ${listRes.result.content?.[0]?.text}`,
);
const listPayload = parseToolText(listRes);
const listedContacts = Array.isArray(listPayload) ? listPayload : listPayload.contacts;
assert.ok(Array.isArray(listedContacts), `expected contacts array, got ${JSON.stringify(listPayload)}`);

// 2. Create the clearly named test contact ("Grok PIM Test").
const createRes = await rpc(
  "tools/call",
  {
    name: "contact",
    arguments: {
      action: "create",
      firstName: TEST_FIRST_NAME,
      lastName: TEST_LAST_NAME,
      organization: INITIAL_ORG,
      email: "grok-pim-test@example.invalid",
    },
  },
  nextId++,
);
assert.notEqual(
  createRes.result.isError,
  true,
  `contact create failed: ${createRes.result.content?.[0]?.text}`,
);
const createPayload = parseToolText(createRes);
const createdId = createPayload.id ?? createPayload.contact?.id;
assert.ok(
  typeof createdId === "string" && createdId.length > 0,
  `expected created contact ID, got ${JSON.stringify(createPayload)}`,
);

// 3. Search for "Grok PIM Test".
const searchRes = await rpc(
  "tools/call",
  { name: "contact", arguments: { action: "search", query: TEST_FULL_NAME, limit: 10 } },
  nextId++,
);
assert.notEqual(
  searchRes.result.isError,
  true,
  `contact search failed: ${searchRes.result.content?.[0]?.text}`,
);
const searchPayload = parseToolText(searchRes);
const searchContacts = Array.isArray(searchPayload) ? searchPayload : searchPayload.contacts;
assert.ok(Array.isArray(searchContacts), `expected search contacts array, got ${JSON.stringify(searchPayload)}`);
assert.ok(
  searchContacts.some(
    (c) =>
      c?.id === createdId ||
      (c?.firstName === TEST_FIRST_NAME && c?.lastName === TEST_LAST_NAME),
  ),
  `created contact ${createdId} not found in search results`,
);

// 4. Update the created test contact.
const updateRes = await rpc(
  "tools/call",
  {
    name: "contact",
    arguments: {
      action: "update",
      id: createdId,
      organization: UPDATED_ORG,
      jobTitle: UPDATED_TITLE,
    },
  },
  nextId++,
);
assert.notEqual(
  updateRes.result.isError,
  true,
  `contact update failed: ${updateRes.result.content?.[0]?.text}`,
);

// 5. Fetch the updated contact and verify fields.
const getRes = await rpc(
  "tools/call",
  { name: "contact", arguments: { action: "get", id: createdId } },
  nextId++,
);
assert.notEqual(
  getRes.result.isError,
  true,
  `contact get failed: ${getRes.result.content?.[0]?.text}`,
);
const getPayload = parseToolText(getRes);
const contact = getPayload.contact ?? getPayload;
assert.equal(contact.firstName, TEST_FIRST_NAME);
assert.equal(contact.lastName, TEST_LAST_NAME);
assert.ok(
  String(contact.organization ?? "").includes(UPDATED_ORG),
  `expected organization to include '${UPDATED_ORG}', got ${JSON.stringify(contact.organization)}`,
);
assert.ok(
  String(contact.jobTitle ?? "").includes(UPDATED_TITLE),
  `expected jobTitle to include '${UPDATED_TITLE}', got ${JSON.stringify(contact.jobTitle)}`,
);

console.log(
  JSON.stringify({
    ok: true,
    endpoint,
    listedCount: listedContacts.length,
    createdId,
    name: TEST_FULL_NAME,
    updatedOrganization: UPDATED_ORG,
    updatedJobTitle: UPDATED_TITLE,
    cleanupHint:
      `Delete "${TEST_FULL_NAME}" in Contacts.app (or on sungrave run: ` +
      `osascript -e 'tell application "Contacts" to delete (every person whose name is "${TEST_FULL_NAME}")' -e 'tell application "Contacts" to save')`,
  }),
);
