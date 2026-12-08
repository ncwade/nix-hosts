#!/usr/bin/env node
/**
 * Filtered stdio JSON-RPC 2.0 proxy for apple-pim's MCP server.
 *
 * Enforces:
 * - Upstream `mail` tool is filtered to read-only actions ONLY:
 *     accounts, mailboxes, messages, get, search, auth_check
 * - All mutating/exfiltration upstream `mail` actions (`send`, `reply`, `move`,
 *   `delete`, `update`, `batch_update`, `batch_delete`, `save_attachment`,
 *   `schema`) and disallowed upstream tools (`calendar`, `reminder`,
 *   `apple-pim`) are rejected before reaching the upstream server.
 * - `auth_check` parameter `trustedSenders` is rejected to prevent arbitrary
 *   filesystem path probing.
 * - Exposes one locally implemented tool, `save_draft`, which saves drafts to
 *   Apple Mail's Drafts folder via osascript (`on run argv`, no shell or
 *   AppleScript interpolation) and never sends mail.
 * - Upstream `contact` tool is filtered to read + non-destructive write actions ONLY:
 *     list, search, get, create, update
 *   (`delete`, `schema`, `groups`, `containers` are rejected before reaching
 *   the upstream server).
 */

import { execFile, spawn } from "node:child_process";
import { dirname, join } from "node:path";
import readline from "node:readline";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);
const __dirname = dirname(fileURLToPath(import.meta.url));

const ALLOWED_TOOL = "mail";
const SAVE_DRAFT_TOOL_NAME = "save_draft";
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

const CONTACT_TOOL = "contact";
const ALLOWED_CONTACT_ACTIONS = [
  "list",
  "search",
  "get",
  "create",
  "update",
];
const ALLOWED_CONTACT_ACTION_SET = new Set(ALLOWED_CONTACT_ACTIONS);
const ALLOWED_CONTACT_PROPERTIES = new Set([
  "action",
  "fields",
  "dryRun",
  "id",
  "group",
  "query",
  "limit",
  "name",
  "firstName",
  "lastName",
  "middleName",
  "namePrefix",
  "nameSuffix",
  "nickname",
  "previousFamilyName",
  "phoneticGivenName",
  "phoneticMiddleName",
  "phoneticFamilyName",
  "phoneticOrganizationName",
  "organization",
  "jobTitle",
  "department",
  "contactType",
  "email",
  "phone",
  "emails",
  "phones",
  "addresses",
  "urls",
  "socialProfiles",
  "instantMessages",
  "relations",
  "birthday",
  "dates",
  "notes",
  "container",
]);

const SAVE_DRAFT_SCRIPT =
  process.env.APPLE_PIM_SAVE_DRAFT_SCRIPT || join(__dirname, "save-draft.applescript");
const DEFAULT_FROM_ACCOUNT = process.env.APPLE_PIM_DEFAULT_FROM || "me@ncwade.com";

const SAVE_DRAFT_TOOL = {
  name: SAVE_DRAFT_TOOL_NAME,
  description:
    "Save a draft email to Apple Mail's Drafts folder without ever sending it. " +
    "Drafts are saved only and never sent. Mail.app must already be running.",
  inputSchema: {
    type: "object",
    properties: {
      to: {
        type: "array",
        items: { type: "string" },
        description:
          "Recipient email addresses (required for new drafts; optional when in_reply_to_id is set).",
      },
      cc: {
        type: "array",
        items: { type: "string" },
        description: "Optional CC email addresses.",
      },
      bcc: {
        type: "array",
        items: { type: "string" },
        description: "Optional BCC email addresses.",
      },
      subject: {
        type: "string",
        description:
          "Email subject (required for new drafts; optional override when in_reply_to_id is set).",
      },
      body: {
        type: "string",
        description: "Plain-text email body.",
      },
      from_account: {
        type: "string",
        description: `Optional sender address or Mail account name (default: ${DEFAULT_FROM_ACCOUNT}).`,
      },
      in_reply_to_id: {
        type: "string",
        description: "Optional RFC 2822 message ID of the message to create a reply draft for.",
      },
    },
    required: ["body"],
  },
  annotations: {
    readOnlyHint: false,
    destructiveHint: false,
    idempotentHint: false,
    openWorldHint: false,
  },
};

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

function makeToolSuccess(id, payload) {
  return {
    jsonrpc: "2.0",
    id,
    result: {
      content: [
        {
          type: "text",
          text: JSON.stringify(payload, null, 2),
        },
      ],
    },
  };
}

function normalizeAddressList(value, fieldName) {
  if (value === undefined) return [];
  if (!Array.isArray(value)) {
    throw new Error(`'${fieldName}' must be an array of email address strings.`);
  }
  return value.map((item) => {
    if (typeof item !== "string") {
      throw new Error(`Each entry in '${fieldName}' must be a string.`);
    }
    const trimmed = item.trim();
    if (!trimmed || /[\r\n\0]/.test(trimmed)) {
      throw new Error(`Invalid email address in '${fieldName}'.`);
    }
    return trimmed;
  });
}

async function ensureMailRunning() {
  try {
    await execFileAsync("/usr/bin/pgrep", ["-x", "Mail"], { timeout: 5000 });
  } catch {
    throw new Error("Mail.app is not running. Open Mail.app before calling save_draft.");
  }
}

async function handleSaveDraft(rawArgs) {
  if (!rawArgs || typeof rawArgs !== "object" || Array.isArray(rawArgs)) {
    throw new Error("save_draft arguments must be an object.");
  }

  if (typeof rawArgs.body !== "string") {
    throw new Error("'body' is required and must be a string.");
  }
  const body = rawArgs.body;

  let inReplyToId = "";
  if (rawArgs.in_reply_to_id !== undefined && rawArgs.in_reply_to_id !== null) {
    if (typeof rawArgs.in_reply_to_id !== "string") {
      throw new Error("'in_reply_to_id' must be a string.");
    }
    inReplyToId = rawArgs.in_reply_to_id.trim();
    if (/[\r\n\0]/.test(inReplyToId)) {
      throw new Error("'in_reply_to_id' contains invalid control characters.");
    }
  }

  const mode = inReplyToId ? "reply" : "new";
  const to = normalizeAddressList(rawArgs.to, "to");
  const cc = normalizeAddressList(rawArgs.cc, "cc");
  const bcc = normalizeAddressList(rawArgs.bcc, "bcc");

  let subject = "";
  if (rawArgs.subject !== undefined && rawArgs.subject !== null) {
    if (typeof rawArgs.subject !== "string") {
      throw new Error("'subject' must be a string.");
    }
    if (/[\r\n\0]/.test(rawArgs.subject)) {
      throw new Error("'subject' contains invalid line breaks.");
    }
    subject = rawArgs.subject;
  }

  if (mode === "new") {
    if (to.length === 0) {
      throw new Error("'to' must contain at least one recipient when creating a new draft.");
    }
    if (!subject.trim()) {
      throw new Error("'subject' is required when creating a new draft.");
    }
  }

  let fromAccount = DEFAULT_FROM_ACCOUNT;
  if (rawArgs.from_account !== undefined && rawArgs.from_account !== null) {
    if (typeof rawArgs.from_account !== "string") {
      throw new Error("'from_account' must be a string.");
    }
    const trimmedFrom = rawArgs.from_account.trim();
    if (/[\r\n\0]/.test(trimmedFrom)) {
      throw new Error("'from_account' contains invalid control characters.");
    }
    if (trimmedFrom) {
      fromAccount = trimmedFrom;
    }
  }

  await ensureMailRunning();

  const argv = [
    SAVE_DRAFT_SCRIPT,
    mode,
    fromAccount,
    subject,
    body,
    inReplyToId,
    String(to.length),
    String(cc.length),
    String(bcc.length),
    ...to,
    ...cc,
    ...bcc,
  ];

  let stdout;
  try {
    ({ stdout } = await execFileAsync("/usr/bin/osascript", argv, {
      timeout: 30_000,
      maxBuffer: 1024 * 1024,
    }));
  } catch (err) {
    const detail = (err.stderr || err.message || "osascript failed").trim();
    throw new Error(`Failed to save draft in Mail.app: ${detail}`);
  }

  let parsed;
  try {
    parsed = JSON.parse(stdout.trim());
  } catch {
    throw new Error(`Unexpected response from save-draft.applescript: ${stdout.trim()}`);
  }

  return {
    success: true,
    saved: true,
    sent: false,
    folder: "Drafts",
    subject: parsed.subject ?? subject,
    from: parsed.from || fromAccount,
    to: Array.isArray(parsed.to) ? parsed.to : to,
    cc: Array.isArray(parsed.cc) ? parsed.cc : cc,
    bcc: Array.isArray(parsed.bcc) ? parsed.bcc : bcc,
    in_reply_to_id: inReplyToId || null,
    id: parsed.id || null,
    message_id: parsed.message_id || null,
  };
}

function validateUpstreamToolCall(msg) {
  const params = msg?.params;
  if (!params || typeof params !== "object") {
    return "Blocked by read-only policy: invalid tools/call params.";
  }

  const toolName = params.name;
  const args = params.arguments && typeof params.arguments === "object" ? params.arguments : {};
  const action = args.action;

  if (toolName === ALLOWED_TOOL) {
    if (typeof action !== "string" || !ALLOWED_ACTION_SET.has(action)) {
      return `Blocked by read-only policy: mail action '${String(action)}' is not permitted. Allowed actions: ${ALLOWED_MAIL_ACTIONS.join(", ")}.`;
    }

    if (Object.prototype.hasOwnProperty.call(args, "trustedSenders")) {
      return "Blocked by read-only policy: 'trustedSenders' path parameter is disabled.";
    }

    return null;
  }

  if (toolName === CONTACT_TOOL) {
    if (typeof action !== "string" || !ALLOWED_CONTACT_ACTION_SET.has(action)) {
      return `Blocked by policy: contact action '${String(action)}' is not permitted. Allowed actions: ${ALLOWED_CONTACT_ACTIONS.join(", ")}.`;
    }

    return null;
  }

  return `Blocked by policy: tool '${String(toolName)}' is disabled. Only read-only '${ALLOWED_TOOL}' actions, '${SAVE_DRAFT_TOOL_NAME}', and non-destructive '${CONTACT_TOOL}' actions are allowed.`;
}

function buildFilteredMailTool(mailTool) {
  if (!mailTool) return null;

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

  return {
    ...mailTool,
    description:
      "Read-only Apple Mail access via local Mail.app / Envelope Index. " +
      `Allowed actions: ${ALLOWED_MAIL_ACTIONS.join(", ")}. ` +
      "Mutating actions (send, reply, move, delete, update, save_attachment) are disabled; use save_draft to save drafts without sending.",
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
}

function buildFilteredContactTool(contactTool) {
  if (!contactTool) return null;

  const rawProps = contactTool.inputSchema?.properties ?? {};
  const filteredProps = {};
  for (const [k, v] of Object.entries(rawProps)) {
    if (!ALLOWED_CONTACT_PROPERTIES.has(k)) continue;
    if (k === "action" && v && typeof v === "object") {
      filteredProps.action = {
        ...v,
        enum: [...ALLOWED_CONTACT_ACTIONS],
        description: `Contact operation (${ALLOWED_CONTACT_ACTIONS.join(", ")})`,
      };
    } else if (k === "id" && v && typeof v === "object") {
      filteredProps.id = {
        ...v,
        description: "Contact ID (get/update)",
      };
    } else {
      filteredProps[k] = v;
    }
  }

  return {
    ...contactTool,
    description:
      "Apple Contacts access via local macOS Contacts framework. " +
      `Allowed actions: ${ALLOWED_CONTACT_ACTIONS.join(", ")}. ` +
      "Destructive action (delete) is disabled.",
    inputSchema: {
      ...(contactTool.inputSchema || { type: "object" }),
      properties: filteredProps,
      required: ["action"],
    },
    annotations: {
      readOnlyHint: false,
      destructiveHint: false,
      idempotentHint: false,
      openWorldHint: false,
    },
  };
}

function filterToolsListResponse(msg) {
  const rawTools = msg?.result?.tools;
  if (!Array.isArray(rawTools)) return msg;

  const mailTool = rawTools.find((t) => t && t.name === ALLOWED_TOOL);
  const contactTool = rawTools.find((t) => t && t.name === CONTACT_TOOL);

  const filteredMail = buildFilteredMailTool(mailTool);
  const filteredContact = buildFilteredContactTool(contactTool);

  return {
    ...msg,
    result: {
      ...msg.result,
      tools: [
        ...(filteredMail ? [filteredMail] : []),
        SAVE_DRAFT_TOOL,
        ...(filteredContact ? [filteredContact] : []),
      ],
    },
  };
}

async function handleClientSingle(msg) {
  if (!msg || typeof msg !== "object") {
    return { forward: msg, localResponse: null };
  }

  if (msg.method === "tools/list" && msg.id !== undefined) {
    toolsListIds.add(idKey(msg.id));
    return { forward: msg, localResponse: null };
  }

  if (msg.method === "tools/call") {
    const toolName = msg?.params?.name;
    if (toolName === SAVE_DRAFT_TOOL_NAME) {
      if (msg.id === undefined) {
        return { forward: null, localResponse: null };
      }
      try {
        const result = await handleSaveDraft(msg.params?.arguments ?? {});
        return { forward: null, localResponse: makeToolSuccess(msg.id, result) };
      } catch (err) {
        return { forward: null, localResponse: makePolicyError(msg.id, err.message) };
      }
    }

    const reason = validateUpstreamToolCall(msg);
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

let clientQueue = Promise.resolve();

function enqueueClientWork(fn) {
  clientQueue = clientQueue.then(fn, (err) => {
    process.stderr.write(`readonly-wrapper: unexpected client queue error: ${err?.stack || err}\n`);
  });
  return clientQueue;
}

const clientRl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
clientRl.on("line", (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;

  enqueueClientWork(async () => {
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
        const { forward, localResponse } = await handleClientSingle(item);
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

    const { forward, localResponse } = await handleClientSingle(parsed);
    if (localResponse !== null) {
      process.stdout.write(`${JSON.stringify(localResponse)}\n`);
    }
    if (forward !== null) {
      child.stdin.write(`${JSON.stringify(forward)}\n`);
    }
  });
});

clientRl.on("close", () => {
  enqueueClientWork(async () => {
    child.stdin.end();
  });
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
