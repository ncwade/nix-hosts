#!/usr/bin/env node
/**
 * Read-only, mail-only stdio JSON-RPC 2.0 filter for apple-pim's MCP server.
 *
 * Enforces:
 * - Only the `mail` tool is advertised or callable.
 * - Only read-only `mail` actions are allowed:
 *     accounts, mailboxes, messages, get, search, auth_check
 * - All mutating/exfiltration actions (`send`, `reply`, `move`, `delete`,
 *   `update`, `batch_update`, `batch_delete`, `save_attachment`, `schema`)
 *   and all non-mail tools (`calendar`, `reminder`, `contact`, `apple-pim`)
 *   are rejected before reaching the upstream server.
 * - `auth_check` parameter `trustedSenders` is rejected to prevent arbitrary
 *   filesystem path probing.
 */

import { spawn } from "node:child_process";
import readline from "node:readline";

const ALLOWED_TOOL = "mail";
const ALLOWED_MAIL_ACTIONS = [
  "accounts",
  "mailboxes",
  "messages",
  "get",
  "search",
  "auth_check",
];
const ALLOWED_ACTION_SET = new Set(ALLOWED_MAIL_ACTIONS);
const ALLOWED_MAIL_PROPERTIES = new Set([
  "action",
  "fields",
  "id",
  "account",
  "mailbox",
  "limit",
  "filter",
  "since",
  "query",
  "field",
  "format",
]);

const serverPath = process.argv[2];
if (!serverPath) {
  process.stderr.write("Usage: readonly-wrapper.mjs <path-to-dist-server.js> [args...]\n");
  process.exit(2);
}

const child = spawn(process.execPath, [serverPath, ...process.argv.slice(3)], {
  stdio: ["pipe", "pipe", "inherit"],
  env: process.env,
});

const toolsListIds = new Set();

function idKey(id) {
  return JSON.stringify(id);
}

function makePolicyError(id, message) {
  return {
    jsonrpc: "2.0",
    id,
    result: {
      content: [
        {
          type: "text",
          text: JSON.stringify({ success: false, error: message }, null, 2),
        },
      ],
      isError: true,
    },
  };
}

function validateToolCall(msg) {
  const params = msg?.params;
  if (!params || typeof params !== "object") {
    return "Blocked by read-only policy: invalid tools/call params.";
  }

  const toolName = params.name;
  if (toolName !== ALLOWED_TOOL) {
    return `Blocked by read-only policy: tool '${String(toolName)}' is disabled. Only read-only '${ALLOWED_TOOL}' actions are allowed.`;
  }

  const args = params.arguments && typeof params.arguments === "object" ? params.arguments : {};
  const action = args.action;
  if (typeof action !== "string" || !ALLOWED_ACTION_SET.has(action)) {
    return `Blocked by read-only policy: mail action '${String(action)}' is not permitted. Allowed actions: ${ALLOWED_MAIL_ACTIONS.join(", ")}.`;
  }

  if (Object.prototype.hasOwnProperty.call(args, "trustedSenders")) {
    return "Blocked by read-only policy: 'trustedSenders' path parameter is disabled.";
  }

  return null;
}

function filterToolsListResponse(msg) {
  const rawTools = msg?.result?.tools;
  if (!Array.isArray(rawTools)) return msg;

  const mailTool = rawTools.find((t) => t && t.name === ALLOWED_TOOL);
  if (!mailTool) {
    return {
      ...msg,
      result: { ...msg.result, tools: [] },
    };
  }

  const rawProps = mailTool.inputSchema?.properties ?? {};
  const filteredProps = {};
  for (const [k, v] of Object.entries(rawProps)) {
    if (!ALLOWED_MAIL_PROPERTIES.has(k)) continue;
    if (k === "action" && v && typeof v === "object") {
      filteredProps.action = {
        ...v,
        enum: [...ALLOWED_MAIL_ACTIONS],
        description: `Read-only mail operation (${ALLOWED_MAIL_ACTIONS.join(", ")})`,
      };
    } else {
      filteredProps[k] = v;
    }
  }

  const filteredMail = {
    ...mailTool,
    description:
      "Read-only Apple Mail access via local Mail.app / Envelope Index. " +
      `Allowed actions: ${ALLOWED_MAIL_ACTIONS.join(", ")}. ` +
      "Mutating actions (send, reply, move, delete, update, save_attachment) are disabled.",
    inputSchema: {
      ...(mailTool.inputSchema || { type: "object" }),
      properties: filteredProps,
      required: ["action"],
    },
    annotations: {
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    },
  };

  return {
    ...msg,
    result: {
      ...msg.result,
      tools: [filteredMail],
    },
  };
}

function handleClientSingle(msg) {
  if (!msg || typeof msg !== "object") {
    return { forward: msg, localResponse: null };
  }

  if (msg.method === "tools/list" && msg.id !== undefined) {
    toolsListIds.add(idKey(msg.id));
    return { forward: msg, localResponse: null };
  }

  if (msg.method === "tools/call") {
    const reason = validateToolCall(msg);
    if (reason !== null) {
      if (msg.id === undefined) {
        return { forward: null, localResponse: null };
      }
      return { forward: null, localResponse: makePolicyError(msg.id, reason) };
    }
  }

  return { forward: msg, localResponse: null };
}

function handleServerSingle(msg) {
  if (!msg || typeof msg !== "object") return msg;
  if (msg.id !== undefined) {
    const key = idKey(msg.id);
    if (toolsListIds.has(key)) {
      toolsListIds.delete(key);
      return filterToolsListResponse(msg);
    }
  }
  return msg;
}

const clientRl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
clientRl.on("line", (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;

  let parsed;
  try {
    parsed = JSON.parse(trimmed);
  } catch {
    child.stdin.write(`${line}\n`);
    return;
  }

  if (Array.isArray(parsed)) {
    const toForward = [];
    const localResponses = [];
    for (const item of parsed) {
      const { forward, localResponse } = handleClientSingle(item);
      if (forward !== null) toForward.push(forward);
      if (localResponse !== null) localResponses.push(localResponse);
    }
    if (localResponses.length > 0) {
      process.stdout.write(`${JSON.stringify(localResponses)}\n`);
    }
    if (toForward.length > 0) {
      child.stdin.write(`${JSON.stringify(toForward)}\n`);
    }
    return;
  }

  const { forward, localResponse } = handleClientSingle(parsed);
  if (localResponse !== null) {
    process.stdout.write(`${JSON.stringify(localResponse)}\n`);
  }
  if (forward !== null) {
    child.stdin.write(`${JSON.stringify(forward)}\n`);
  }
});

clientRl.on("close", () => {
  child.stdin.end();
});

const serverRl = readline.createInterface({ input: child.stdout, crlfDelay: Infinity });
serverRl.on("line", (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;

  let parsed;
  try {
    parsed = JSON.parse(trimmed);
  } catch {
    process.stdout.write(`${line}\n`);
    return;
  }

  if (Array.isArray(parsed)) {
    process.stdout.write(`${JSON.stringify(parsed.map(handleServerSingle))}\n`);
  } else {
    process.stdout.write(`${JSON.stringify(handleServerSingle(parsed))}\n`);
  }
});

child.on("error", (err) => {
  process.stderr.write(`readonly-wrapper: failed to spawn server: ${err.message}\n`);
  process.exit(1);
});

child.on("exit", (code, signal) => {
  if (signal) {
    process.kill(process.pid, signal);
  } else {
    process.exit(code ?? 0);
  }
});
