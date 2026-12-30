#!/usr/bin/env node
// Code Mode over Aperture's MCP gateway: two tools (search, execute) instead of ~400.
// Env: APERTURE_MCP_URL (required), CODEMODE_EXCLUDE (comma-separated tool names to hide),
// CODEMODE_ASK_CLIENTS (comma-separated client names: these see the CODEMODE_EXCLUDE tools when
// they can show Nico a question, and each call to one asks him, see approval.mjs),
// CODEMODE_INCLUDE (comma-separated: expose only these),
// CODEMODE_LOG (JSONL call log; default $XDG_STATE_HOME/aperture-codemode/calls.jsonl, "off" disables),
// CODEMODE_HTTP_PORT (serve stateless Streamable HTTP on CODEMODE_HTTP_HOST:port/mcp instead of
// stdio, so every client shares one process, one upstream connection and one tool cache),
// CODEMODE_HTTP_ALLOWED_HOSTS (comma-separated Host values accepted over HTTP; all if unset),
// CODEMODE_HTTP_CLIENT (call-log client name when the URL has no `?client=`),
// CODEMODE_OAUTH_ISSUER + CODEMODE_OAUTH_AUDIENCE (comma-separated) + CODEMODE_OAUTH_RESOURCE
// (internet-facing instance: /mcp needs a user's access token from that issuer; see makeAuth),
// CODEMODE_OAUTH_JWKS_URL (where to fetch the issuer's keys; default from its discovery),
// CODEMODE_OAUTH_ISSUER_URL (where to fetch the issuer's metadata; default the issuer),
// CODEMODE_DIRECT (JSON: connectors served here, not by Aperture; see Direct),
// CODEMODE_ASK (comma-separated connectors: `execute` asks Nico before a tool of theirs that is
// neither read-only nor marked harmless, see approval.mjs),
// CODEMODE_ASK_TOOLS (comma-separated tool names: `execute` always asks Nico before these),
// CODEMODE_LOG_MODE (octal mode of the call log; default 600),
// CODEMODE_SERVE=direct (serve only the CODEMODE_DIRECT connectors, each as a plain MCP server
// at /direct/<id> for Aperture, behind the bearer CODEMODE_DIRECT_TOKEN; see serveDirect).
import { createHash, createPublicKey, randomUUID, timingSafeEqual, verify as verifySignature } from "node:crypto";
import { createServer } from "node:http";
import {
  appendFileSync,
  chmodSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  renameSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { registerHooks } from "node:module";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport, StreamableHTTPError } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { CallToolRequestSchema, ListToolsRequestSchema } from "@modelcontextprotocol/sdk/types.js";
// The agents' side is on SDK v2: only it can ask the user something (MCP 2026-07-28). The
// upstream side (Aperture, direct connectors) stays on v1, nothing there needs the new one.
import { toNodeHandler } from "@modelcontextprotocol/node";
import {
  CLIENT_INFO_META_KEY,
  createMcpHandler,
  isLegacyRequest,
  McpServer,
  WebStandardStreamableHTTPServerTransport,
} from "@modelcontextprotocol/server";
import { serveStdio } from "@modelcontextprotocol/server/stdio";
import { z } from "zod";
import { Approvals, canAsk } from "./approval.mjs";
import { runSandbox } from "./sandbox.mjs";

// @cloudflare/codemode's main entry imports `cloudflare:workers` for its Durable Object
// runtime, which we don't use; the type generator and normalizeCode are plain JS.
registerHooks({
  resolve: (specifier, context, next) =>
    specifier === "cloudflare:workers"
      ? {
          url: "data:text/javascript,export class DurableObject{};export class RpcTarget{};export class WorkerEntrypoint{}",
          shortCircuit: true,
        }
      : next(specifier, context),
});
const { generateTypesFromJsonSchema, normalizeCode, sanitizeToolName } = await import(
  "@cloudflare/codemode"
);

const MAX_CHARS = 24_000;
const TOOLS_TTL_MS = 10 * 60_000;
const LOG_MAX_BYTES = 10 << 20;

/**
 * Aperture logs the model's `execute` call (code and result) but not the tool calls the code
 * makes, so every run and upstream call goes to a local JSONL file. Rotates to `.1` at 10 MB.
 * `mode` is 0600 unless the file is shared with a group (the Pi's agents).
 */
export function makeLogger(file, mode = 0o600) {
  if (!file) return () => {};
  return (entry) => {
    try {
      mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
      try {
        // A file that already existed keeps its mode: narrow it before writing code and inputs.
        chmodSync(file, mode);
        if (statSync(file).size > LOG_MAX_BYTES) renameSync(file, `${file}.1`);
      } catch (e) {
        if (e.code !== "ENOENT") throw e;
      }
      appendFileSync(file, `${JSON.stringify({ ts: new Date().toISOString(), ...entry })}\n`, { mode });
    } catch (e) {
      console.error(`aperture-codemode: log write failed: ${e.message}`);
    }
  };
}

const clip = (v, n) => {
  const s = typeof v === "string" ? v : JSON.stringify(v);
  return s && s.length > n ? `${s.slice(0, n)}…` : s;
};

const sessionExpired = (error) =>
  error instanceof StreamableHTTPError && error.code === 404 && /session not found/i.test(error.message);

export class Upstream {
  constructor(url, exclude = [], include = [], headers = {}) {
    this.url = url;
    this.headers = headers;
    this.exclude = new Set(exclude);
    this.include = new Set(include);
    this.cache = null;
    this.connection = null;
  }

  async withClient(operation) {
    if (!this.connection) {
      const client = new Client({ name: "aperture-codemode", version: "0.1.0" });
      this.connection = {
        client,
        ready: client.connect(
          new StreamableHTTPClientTransport(new URL(this.url), { requestInit: { headers: this.headers } }),
        ),
        inFlight: 0,
      };
    }
    const connection = this.connection;
    connection.inFlight++;
    let connected = false;
    try {
      await connection.ready;
      connected = true;
      return await operation(connection.client, connection);
    } catch (error) {
      if (this.connection === connection && (!connected || sessionExpired(error))) this.drop();
      throw error;
    } finally {
      // Let concurrent calls finish on the retired connection before closing it.
      if (--connection.inFlight === 0 && this.connection !== connection) {
        await connection.client.close().catch(() => {});
      }
    }
  }

  /** Forgets the connection, and with it the listing it made. */
  drop() {
    this.connection = null;
    this.cache = null;
    this.listing = null;
  }

  /** @returns {Promise<Map<string, object>>} sanitized name → upstream tool */
  async tools(retryExpired = true) {
    if (this.cache && Date.now() - this.cache.at < TOOLS_TTL_MS) return this.cache.tools;
    if (!this.listing) {
      const listing = this.list().finally(() => {
        if (this.listing === listing) this.listing = null;
      });
      this.listing = listing;
    }
    try {
      return await this.listing;
    } catch (error) {
      if (!retryExpired || !sessionExpired(error)) throw error;
      return this.tools(false);
    }
  }

  /**
   * The listing for tool descriptions: a stale cache is returned at once and refreshed in
   * the background, so a shared server never holds a request on a slow upstream listing.
   */
  async known() {
    if (!this.cache) return this.tools();
    if (Date.now() - this.cache.at >= TOOLS_TTL_MS) this.tools().catch(() => {});
    return this.cache.tools;
  }

  async list() {
    return this.withClient(async (client, connection) => {
      const tools = new Map();
      const restricted = new Map();
      for (const t of await listAll(client)) {
        if (this.include.size && !this.include.has(t.name)) continue;
        (this.exclude.has(t.name) ? restricted : tools).set(sanitizeToolName(t.name), t);
      }
      if (this.connection === connection) this.cache = { at: Date.now(), tools, restricted };
      return tools;
    });
  }

  /** The excluded tools, like `tools()`: `call` refuses them, only an approved call `invoke`s one. */
  async restricted() {
    await this.tools();
    return this.cache?.restricted ?? new Map();
  }

  async call(name, input) {
    const tool = (await this.tools()).get(name);
    if (!tool) throw new Error(`Unknown tool codemode.${name}; use search to find tool names`);
    return this.invoke(tool.name, input);
  }

  /** Calls an upstream tool by its real name, excluded or not: only server code passes one. */
  async invoke(upstreamName, input, retryCold = true) {
    const send = () =>
      this.withClient((client) =>
        client.callTool({ name: upstreamName, arguments: input }, undefined, { timeout: 120_000 }),
      );
    // A 404 for the session means the call was turned away unread, so even a write can go again on
    // a new one. Seen when a deploy reloaded Aperture while a call waited for Nico's approval.
    const r = await send().catch((e) => {
      if (sessionExpired(e)) return send();
      throw e;
    });
    const text = (r.content ?? [])
      .filter((c) => c.type === "text")
      .map((c) => c.text)
      .join("\n");
    if (r.isError) {
      // Aperture gives a call ~30 s. A sleeping backend that needs longer answers
      // "request timeout" but keeps starting, so a read can simply be asked again.
      // A write may have run: say so instead of repeating it.
      if (COLD_START_TIMEOUT.test(text)) {
        if (retryCold && READ_ONLY.test(upstreamName)) return this.invoke(upstreamName, input, false);
        throw new Error(
          `${text} (the backend was probably asleep and is now starting; the call may not have run: check with a read tool before repeating a write)`,
        );
      }
      throw new Error(text || `${upstreamName} failed`);
    }
    if (r.structuredContent != null) return r.structuredContent;
    try {
      return JSON.parse(text);
    } catch {
      return text;
    }
  }
}

async function listAll(client) {
  const tools = [];
  let cursor;
  do {
    const page = await client.listTools(cursor ? { cursor } : undefined, { timeout: 120_000 });
    tools.push(...page.tools);
    cursor = page.nextCursor;
  } while (cursor);
  return tools;
}

const COLD_START_TIMEOUT = /request timeout/i;
const READ_ONLY = /^[a-z0-9]+_(?:[a-z0-9]+_)*?(?:get|list|search|find|read|query|check|fetch|describe|status)(?:_|$)/i;

const connectorOf = (name) => name.split("_")[0];

export function connectors(tools) {
  const counts = new Map();
  for (const t of tools.values()) counts.set(connectorOf(t.name), (counts.get(connectorOf(t.name)) ?? 0) + 1);
  return [...counts].map(([c, n]) => `${c} (${n})`).join(", ");
}

const DIRECT_REFRESH_MS = 24 * 3600_000;
const DIRECT_RETRY_MS = 10 * 60_000;
const DIRECT_LIST_WAIT_MS = 5_000;

const sameServer = (a, b) => a?.name === b?.name && a?.version === b?.version;

/**
 * A sleepy connector reached directly instead of through Aperture. Aperture re-lists every
 * connector about hourly, and listing one of these boots its whole app (Sure, Dawarich…).
 * Here its tool list is kept on disk, so the app wakes only for a call. The list is fetched
 * again when the connector's config (`revision`) changes, and after a call when the app
 * reports another version or the list is a day old: the app is awake then anyway.
 * Each call opens its own session and closes it, so no stream keeps the app awake and no
 * session outlives the app's idle stop. Tools keep Aperture's `<id>_<tool>` names;
 * `include` is Aperture's grant list for the connector (its own tool names), all if empty.
 */
export class Direct extends Upstream {
  constructor(id, url, { headers = {}, include = [], revision = "", file = null, refreshMs = DIRECT_REFRESH_MS } = {}) {
    super(url, [], include, headers);
    Object.assign(this, { id, revision, file, refreshMs, refreshing: null, failedAt: 0, server: null });
    let saved = null;
    try {
      saved = file && JSON.parse(readFileSync(file, "utf8"));
    } catch {}
    if (saved?.revision === revision && Array.isArray(saved.tools))
      this.cache = { at: saved.at, server: saved.server ?? null, tools: this.named(saved.tools) };
  }

  named(tools) {
    return new Map(
      tools
        .filter((t) => !this.include.size || this.include.has(t.name))
        .map((t) => {
          const name = `${this.id}_${t.name}`;
          return [sanitizeToolName(name), { ...t, name, remote: t.name }];
        }),
    );
  }

  /** A failed call keeps the saved list: listing again would only wake the app. */
  drop() {
    this.connection = null;
    this.listing = null;
  }

  async withClient(operation) {
    try {
      return await super.withClient(async (client, connection) => {
        this.server = client.getServerVersion() ?? null;
        return operation(client, connection);
      });
    } finally {
      const connection = this.connection;
      if (connection && connection.inFlight === 0) {
        this.connection = null;
        await connection.client.close().catch(() => {});
      }
    }
  }

  async tools(retryExpired = true) {
    if (this.cache) return this.cache.tools;
    // A down app is not woken by every search.
    if (Date.now() - this.failedAt < DIRECT_RETRY_MS) throw new Error(`${this.id} unavailable, retried later`);
    try {
      return await super.tools(retryExpired);
    } catch (e) {
      this.failedAt = Date.now();
      throw e;
    }
  }

  async list() {
    return this.withClient(async (client) => {
      const raw = await listAll(client);
      const tools = this.named(raw);
      this.cache = { at: Date.now(), server: this.server, tools };
      this.save(raw);
      return tools;
    });
  }

  save(tools) {
    if (!this.file) return;
    try {
      mkdirSync(dirname(this.file), { recursive: true, mode: 0o700 });
      const tmp = `${this.file}.${process.pid}`;
      const entry = { revision: this.revision, at: this.cache.at, server: this.cache.server, tools };
      writeFileSync(tmp, JSON.stringify(entry), { mode: 0o600 });
      renameSync(tmp, this.file);
    } catch (e) {
      console.error(`aperture-codemode: ${this.id} tool list not saved: ${e.message}`);
    }
  }

  async call(name, input) {
    const tool = (await this.tools()).get(name);
    if (!tool) throw new Error(`Unknown tool codemode.${name}; use search to find tool names`);
    const result = await this.invoke(tool.remote, input);
    this.refreshIfStale();
    return result;
  }

  /** The app's own result for one of its granted tools, by its own name (serveDirect). */
  async forward(remote, input) {
    const tools = [...(await this.tools()).values()];
    if (!tools.some((t) => t.remote === remote)) throw new Error(`Unknown tool ${remote}`);
    const result = await this.withClient((client) =>
      client.callTool({ name: remote, arguments: input }, undefined, { timeout: 120_000 }),
    );
    this.refreshIfStale();
    return result;
  }

  /** The app is awake after a call: list again if it changed version or the list is old. */
  refreshIfStale() {
    if (sameServer(this.server, this.cache?.server) && Date.now() - this.cache.at <= this.refreshMs) return;
    this.refreshing ??= this.list()
      .catch((e) => console.error(`aperture-codemode: ${this.id} list refresh failed: ${e.message}`))
      .finally(() => {
        this.refreshing = null;
      });
  }
}

/** Aperture's connectors and the direct ones as one tool set. */
export class Hub {
  constructor(upstream, directs) {
    this.upstream = upstream;
    this.directs = directs;
  }

  /** A direct connector with no saved list gets a few seconds; its listing goes on behind. */
  async merged(get) {
    const parts = await Promise.all([
      get(this.upstream),
      ...this.directs.map((d) => {
        const listed = get(d).catch((e) => {
          console.error(`aperture-codemode: ${d.id} tools unavailable: ${e.message}`);
          return new Map();
        });
        if (d.cache) return listed;
        const wait = new Promise((r) => setTimeout(() => r(new Map()), DIRECT_LIST_WAIT_MS).unref());
        return Promise.race([listed, wait]);
      }),
    ]);
    return new Map(parts.flatMap((m) => [...m]));
  }

  tools() {
    return this.merged((u) => u.tools());
  }

  known() {
    return this.merged((u) => u.known());
  }

  call(name, input) {
    return (this.directs.find((d) => name.startsWith(`${d.id}_`)) ?? this.upstream).call(name, input);
  }

  /** Excluded tools are Aperture's, and so are the real upstream names passed to `invoke`. */
  restricted() {
    return this.upstream.restricted();
  }

  invoke(name, input) {
    return this.upstream.invoke(name, input);
  }
}

/**
 * A secret by name: from the environment, a credential file of that name, or a `NAME=value`
 * line of another credential file (systemd LoadCredential of an env file).
 */
export function readSecret(name, env = process.env) {
  if (env[name]) return env[name];
  const dir = env.CREDENTIALS_DIRECTORY;
  if (dir) {
    let files = [];
    try {
      files = readdirSync(dir);
    } catch {}
    if (files.includes(name)) return readFileSync(join(dir, name), "utf8").trim();
    const line = new RegExp(`^(?:export )?${name}=(.*)$`, "m");
    for (const f of files) {
      const m = line.exec(readFileSync(join(dir, f), "utf8"));
      if (m) return m[1].trim().replace(/^(["'])(.*)\1$/, "$2");
    }
  }
  throw new Error(`secret ${name} missing`);
}

/**
 * Direct connectors from `spec` ({id: {url, auth?, tools?}}, Aperture's connector shape plus
 * its tool grant): auth is `bearer_token` or a header `api_key` with an `env:NAME` secret
 * (readSecret). A connector whose secret is missing is left out. Its saved list is tied to
 * a hash of its entry, so changing one connector re-lists that one only.
 */
export function directConnectors(spec, { env = process.env, dir = null } = {}) {
  const out = [];
  for (const [id, c] of Object.entries(spec)) {
    try {
      const secret = (ref) => readSecret(String(ref).replace(/^env:/, ""), env);
      const headers = {};
      if (c.auth?.type === "bearer_token") headers.Authorization = `Bearer ${secret(c.auth.secret)}`;
      else if (c.auth?.type === "api_key" && c.auth.in === "header") headers[c.auth.name] = secret(c.auth.secret);
      else if (c.auth) throw new Error(`auth ${c.auth.type} not supported`);
      out.push(
        new Direct(id, c.url, {
          headers,
          include: c.tools ?? [],
          revision: createHash("sha256").update(JSON.stringify(c)).digest("hex"),
          file: dir && join(dir, `direct-${id}.json`),
        }),
      );
    } catch (e) {
      console.error(`aperture-codemode: connector ${id} left out: ${e.message}`);
    }
  }
  return out;
}

/** One direct connector as a plain MCP server, under the app's own tool names. */
export function directServer(direct) {
  const server = new Server({ name: `codemode-direct-${direct.id}`, version: "0.1.0" }, { capabilities: { tools: {} } });
  server.setRequestHandler(ListToolsRequestSchema, async () => ({
    tools: [...(await direct.tools()).values()].map(({ name: _, remote, ...t }) => ({ ...t, name: remote })),
  }));
  server.setRequestHandler(CallToolRequestSchema, async (req) => {
    try {
      return await direct.forward(req.params.name, req.params.arguments ?? {});
    } catch (e) {
      return { content: [{ type: "text", text: e.message }], isError: true };
    }
  });
  return server;
}

/**
 * The direct connectors for Aperture, one per path: /direct/<id>. Aperture re-lists every
 * connector about hourly; here a listing is answered from the saved list, so it wakes this
 * small process but not the app. Every request needs `Authorization: Bearer <token>`.
 */
export function serveDirect(directs, token) {
  const byId = new Map(directs.map((d) => [d.id, d]));
  const expected = Buffer.from(`Bearer ${token}`);
  const authorized = (header) => {
    const got = Buffer.from(String(header ?? ""));
    return got.length === expected.length && timingSafeEqual(got, expected);
  };
  return createServer(async (req, res) => {
    let url;
    try {
      url = new URL(req.url ?? "/", "http://localhost");
    } catch {
      return res.writeHead(400).end();
    }
    if (url.pathname === "/health") return res.writeHead(200).end("ok\n");
    const direct = byId.get(/^\/direct\/([a-z0-9]+)$/.exec(url.pathname)?.[1]);
    if (!direct) return res.writeHead(404).end();
    if (!authorized(req.headers.authorization)) return res.writeHead(401).end();
    if (req.method !== "POST") return res.writeHead(405, { Allow: "POST" }).end();
    try {
      const server = directServer(direct);
      const transport = new StreamableHTTPServerTransport({ sessionIdGenerator: undefined, enableJsonResponse: true });
      res.on("close", () => {
        transport.close();
        server.close();
      });
      await server.connect(transport);
      await transport.handleRequest(req, res);
    } catch (e) {
      console.error(`aperture-codemode: direct ${direct.id} request failed: ${e.message}`);
      if (!res.headersSent) res.writeHead(500).end();
    }
  });
}

/** Keyword search over tool names and descriptions; returns TypeScript declarations. */
export function search(tools, query, limit = 10) {
  const terms = query.toLowerCase().split(/[^a-z0-9]+/).filter(Boolean);
  if (terms.length === 0) return `No query. Connectors: ${connectors(tools)}`;
  const scored = [];
  for (const [key, t] of tools) {
    const name = key.toLowerCase();
    const desc = (t.description ?? "").toLowerCase();
    let score = 0;
    for (const term of terms) {
      if (connectorOf(name) === term) score += 4;
      else if (name.includes(term)) score += 3;
      if (desc.includes(term)) score += 1;
    }
    if (score > 0) scored.push([score, key, t]);
  }
  scored.sort((a, b) => b[0] - a[0] || a[1].localeCompare(b[1]));
  const hits = scored.slice(0, limit);
  if (hits.length === 0) return `No tool matches "${query}". Connectors: ${connectors(tools)}`;
  const types = generateTypesFromJsonSchema(
    Object.fromEntries(
      hits.map(([, key, t]) => [key, { description: t.description, inputSchema: t.inputSchema }]),
    ),
  );
  const more = scored.length > hits.length ? `\n// ${scored.length - hits.length} more matches; refine the query.` : "";
  return types + more;
}

const truncate = (s) =>
  s.length > MAX_CHARS ? `${s.slice(0, MAX_CHARS)}\n… truncated (${s.length} chars): return less.` : s;

const text = (s, isError = false) => ({ content: [{ type: "text", text: truncate(s) }], isError });

export async function buildServer(
  upstream,
  log = () => {},
  client = "unknown",
  listWaitMs = Infinity,
  { approvals = null, askClients = null, stdio = false } = {},
) {
  let known = "";
  try {
    // A cold upstream listing wakes sleeping connectors (30 s+): past listWaitMs the
    // description goes without the connector list rather than holding the client.
    const listed = upstream.known();
    listed.catch(() => {});
    // Clear the timer once the race settles: its closure shares this function's scope, so a
    // pending timer kept every request's McpServer (and its Ajv) alive for listWaitMs.
    let timer;
    const tools = await (listWaitMs === Infinity
      ? listed
      : Promise.race([
          listed,
          new Promise((_, no) => {
            timer = setTimeout(() => no(new Error("listing still running")), listWaitMs);
            timer.unref();
          }),
        ]).finally(() => clearTimeout(timer)));
    known = ` Connectors: ${connectors(tools)}.`;
  } catch (e) {
    console.error(`aperture-codemode: tool listing failed at start: ${e.message}`);
  }

  const server = new McpServer({ name: "aperture-codemode", version: "0.1.0" });
  // Over HTTP the URL (or CODEMODE_HTTP_CLIENT) names the client; on stdio it names itself.
  const clientName = (ctx) =>
    client !== "unknown"
      ? client
      : (ctx.mcpReq.envelope?.[CLIENT_INFO_META_KEY]?.name ?? server.server.getClientVersion()?.name ?? client);
  // Whether this caller's guarded calls ask Nico. With `askClients`, only for those apps and only
  // when they can show the question; the others never see the excluded tools.
  const asks = (ctx) => Boolean(approvals && (!askClients || (askClients.has(clientName(ctx)) && able(ctx))));
  // Claude Code falls back to the 2025 protocol when we are slow to start, and remembers it: on
  // stdio, that one can ask too. Over HTTP a 2025 client has no channel for it.
  const able = (ctx) => canAsk(ctx, stdio ? server.server.getClientCapabilities() : undefined);
  server.registerTool(
    "search",
    {
      description:
        "Find tools of Nico's self-hosted services (mail, calendar, finance, photos, notes, home…) " +
        "and get their TypeScript declarations for use in `execute`. Query with keywords, e.g. " +
        `"sure transactions" or "immich search".${known}`,
      inputSchema: z.object({
        query: z.string().describe("Keywords; a connector name lists its tools first"),
        limit: z.number().int().min(1).max(30).optional().describe("Max tools returned (default 10)"),
      }),
      annotations: { readOnlyHint: true },
    },
    async ({ query, limit }, ctx) => {
      log({ event: "search", client: clientName(ctx), query });
      try {
        const tools = await upstream.tools();
        const all = asks(ctx) ? new Map([...tools, ...(await upstream.restricted())]) : tools;
        return text(search(all, query, limit ?? 10));
      } catch (e) {
        return text(`search failed: ${e.message}`, true);
      }
    },
  );

  server.registerTool(
    "execute",
    {
      description:
        "Run JavaScript calling the tools found with `search`, chaining and filtering results " +
        "in code so only what matters comes back. Write an async arrow function that returns " +
        "the result: `async () => { const a = await codemode.sure_get_accounts({}); return a; }`. " +
        "Each `codemode.<tool>(input)` returns parsed JSON (or text) and throws on tool errors. " +
        "QuickJS sandbox: no fetch, fs, require or timers; console.log output is returned. 120 s limit." +
        (approvals && (!askClients || client === "unknown" || askClients.has(client))
          ? " Some calls wait for Nico's approval (sending, sharing, booking, deleting, old chat history" +
            [...approvals.connectors].map((c) => `, ${c} tools that start or change something`).join("") +
            "): his app shows him the exact input, so call the " +
            "tool directly instead of asking in chat first. A refusal ends the run."
          : ""),
      inputSchema: z.object({ code: z.string().describe("An async arrow function") }),
    },
    async ({ code }, ctx) => {
      if (!asks(ctx)) return executed(await sandboxed(code, clientName(ctx)));
      try {
        const run =
          approvals.resume(ctx, code) ??
          approvals.start(code, (run) => sandboxed(code, clientName(ctx), { run, able: able(ctx) }));
        const ask = await run.next();
        return ask ? approvals.request(ask) : executed(run.out);
      } catch (e) {
        return text(e.message, true);
      }
    },
  );

  /** Runs `code`, logging it and each upstream call. `gate`: the run whose guarded calls Nico approves. */
  async function sandboxed(code, client, gate = null) {
    const run = randomUUID().slice(0, 8);
    const started = Date.now();
    const out = await runSandbox(normalizeCode(code), async (tool, input, hold) => {
      const restricted = gate && (await upstream.restricted()).get(tool);
      if (gate && (restricted || approvals.needed(tool, (await upstream.tools()).get(tool)))) {
        const entry = { event: "approval", run, client, tool, input: clip(input, 500) };
        try {
          await hold(approvals.ask(gate.run, tool, input, gate.able));
          log({ ...entry, ok: true });
        } catch (e) {
          log({ ...entry, ok: false, error: e.message });
          throw e;
        }
      }
      const t = Date.now();
      const entry = { event: "call", run, client, tool, input: clip(input, 500) };
      try {
        const result = await (restricted ? upstream.invoke(restricted.name, input) : upstream.call(tool, input));
        log({ ...entry, ms: Date.now() - t, ok: true, bytes: JSON.stringify(result ?? null).length });
        return result;
      } catch (e) {
        log({ ...entry, ms: Date.now() - t, ok: false, error: clip(e.message, 300) });
        throw e;
      }
    });
    log({
      event: "execute",
      run,
      client,
      ms: Date.now() - started,
      ok: !out.error,
      ...(out.error && { error: clip(out.error, 300) }),
      code: clip(code, 4000),
    });
    return out;
  }

  function executed(out) {
    const logs = out.logs.length ? `\n\nconsole:\n${out.logs.join("\n")}` : "";
    if (out.error) return text(`Error: ${out.error}${logs}`, true);
    return text(JSON.stringify(out.result, null, 2) + logs);
  }

  return server;
}

const b64json = (part) => JSON.parse(Buffer.from(part, "base64url").toString("utf8"));

/**
 * OAuth 2.1 resource server (MCP authorization spec) for an instance reached from the
 * internet, e.g. by ChatGPT: every /mcp request carries an RS256 JWT access token (RFC 9068,
 * `typ: at+jwt`) issued by `issuer` (Pocket ID) for one of `audiences` (the client id, or the
 * resource URL when the client sent RFC 8707 `resource`). Which users get one is the issuer's
 * business (the client's allowed groups). Pocket ID also gives any confidential client a
 * client_credentials token, `sub: client-<id>`, with no user behind it: refused.
 * `resource` is the public URL of /mcp; its RFC 9728 metadata tells the client where to log in.
 */
export function makeAuth({
  issuer,
  audiences,
  resource,
  jwksUrl,
  issuerUrl = issuer,
  tokenEndpoint,
  fetchImpl = fetch,
  now = () => Date.now(),
}) {
  const pub = new URL(resource);
  const metadataUrl = `${pub.origin}/.well-known/oauth-protected-resource${pub.pathname}`;
  let keys = new Map();
  let fetchedAt = 0;
  let loading = null;
  let serverMeta = null;

  async function loadKeys() {
    fetchedAt = now(); // also on failure: a down issuer is asked once a minute, not per request
    let url = jwksUrl;
    if (!url) {
      const discovery = await fetchImpl(`${issuer}/.well-known/openid-configuration`);
      if (!discovery.ok) throw new Error(`discovery ${discovery.status}`);
      url = (await discovery.json()).jwks_uri;
    }
    const res = await fetchImpl(url);
    if (!res.ok) throw new Error(`jwks ${res.status}`);
    const next = new Map();
    for (const k of (await res.json()).keys ?? []) {
      if (k.kty === "RSA" && k.kid) next.set(k.kid, createPublicKey({ key: k, format: "jwk" }));
    }
    keys = next;
  }

  /** The key for `kid`, refetching the key set (at most once a minute) for an unknown or stale one. */
  async function key(kid) {
    if (!keys.has(kid) || now() - fetchedAt > 3600_000) {
      if (now() - fetchedAt > 60_000) {
        loading ??= loadKeys()
          .catch((e) => console.error(`aperture-codemode: signing keys not refreshed: ${e.message}`))
          .finally(() => {
            loading = null;
          });
        await loading;
      }
    }
    return keys.get(kid);
  }

  /** @returns {Promise<object>} the token's claims; throws on anything invalid. */
  async function verify(token) {
    const parts = token.split(".");
    if (parts.length !== 3) throw new Error("not a JWT");
    const header = b64json(parts[0]);
    if (header.alg !== "RS256") throw new Error(`alg ${header.alg} refused`);
    // An ID token has the same issuer, audience and key: only an access token goes.
    if (!/^(application\/)?at\+jwt$/i.test(header.typ ?? "")) throw new Error(`typ ${header.typ} refused`);
    const k = await key(header.kid);
    if (!k) throw new Error("unknown signing key");
    const signed = Buffer.from(`${parts[0]}.${parts[1]}`);
    if (!verifySignature("RSA-SHA256", signed, k, Buffer.from(parts[2], "base64url")))
      throw new Error("bad signature");
    const claims = b64json(parts[1]);
    const t = now() / 1000;
    if (claims.iss !== issuer) throw new Error("wrong issuer");
    const aud = Array.isArray(claims.aud) ? claims.aud : [claims.aud];
    if (!aud.some((a) => audiences.includes(a))) throw new Error("wrong audience");
    if (typeof claims.sub !== "string" || !claims.sub || claims.sub.startsWith("client-"))
      throw new Error("no user");
    if (typeof claims.exp !== "number" || claims.exp < t - 30) throw new Error("expired");
    if (typeof claims.nbf === "number" && claims.nbf > t + 30) throw new Error("not yet valid");
    return claims;
  }

  return {
    metadataUrl,
    metadata: {
      resource,
      authorization_servers: [issuer],
      scopes_supported: ["openid", "profile", "email", "offline_access"],
      bearer_methods_supported: ["header"],
      resource_name: "Nico's self-hosted services",
    },
    /**
     * The issuer's RFC 8414 metadata. ChatGPT looks for it on the MCP server's own host rather
     * than at `authorization_servers` (Pocket ID's :8443), so it is served here too. ChatGPT's
     * servers only call port 443, so `tokenEndpoint` (a 443 proxy to the issuer's) replaces
     * `token_endpoint`; the browser still logs in on the issuer itself.
     */
    async serverMetadata() {
      if (serverMeta && now() - serverMeta.at < 600_000) return serverMeta.body;
      const res = await fetchImpl(`${issuerUrl}/.well-known/oauth-authorization-server`);
      if (!res.ok) throw new Error(`issuer metadata ${res.status}`);
      let body = await res.text();
      if (tokenEndpoint) body = JSON.stringify({ ...JSON.parse(body), token_endpoint: tokenEndpoint });
      serverMeta = { at: now(), body };
      return serverMeta.body;
    },
    /** null when authorized, else the 401 to send. */
    async check(req) {
      const m = /^Bearer\s+(\S+)$/i.exec(req.headers.authorization ?? "");
      const challenge = (extra = "") => ({
        "WWW-Authenticate": `Bearer resource_metadata="${metadataUrl}"${extra}`,
      });
      if (!m) return challenge();
      try {
        await verify(m[1]);
        return null;
      } catch (e) {
        console.error(`aperture-codemode: token refused: ${e.message}`);
        return challenge(', error="invalid_token"');
      }
    },
    verify,
  };
}

/** Logs which protocol a client speaks and what it can show: whether it can ask Nico at all. */
function logClient(log, client, request) {
  request
    .json()
    .then(({ method, params }) => {
      const meta = params?._meta ?? {};
      const capabilities = params?.capabilities ?? meta["io.modelcontextprotocol/clientCapabilities"];
      if (capabilities)
        log({
          event: "client",
          client,
          method,
          protocol: params.protocolVersion ?? meta["io.modelcontextprotocol/protocolVersion"],
          capabilities: clip(capabilities, 500),
        });
    })
    .catch(() => {});
}

/**
 * Stateless Streamable HTTP: a fresh McpServer per POST /mcp, all sharing `upstream`.
 * Stateless, so a restart (socket-activated idle exit) never strands a client's session.
 * `?client=<name>` labels the call log. GET /health answers for readiness probes.
 * DNS rebinding: a browser page must not drive the loopback listener, so a request with an
 * Origin (agents send none) or a Host outside `allowedHosts` (when given) gets 403.
 * With `auth` (makeAuth), /mcp instead needs a valid bearer token (a browser page has none,
 * so Origin no longer matters) and the protected-resource metadata is served for discovery.
 */
export function serveHttp(
  upstream,
  log = () => {},
  allowedHosts = [],
  { auth = null, defaultClient = "unknown", approvals = null, askClients = null } = {},
) {
  const hosts = new Set(allowedHosts);
  const failed = (e) => console.error(`aperture-codemode: request failed: ${e.message}`);
  return createServer(async (req, res) => {
    // One request per connection. A kept-alive socket that Node closes after 5 s idle stays
    // half-open in clients that only notice on next use (Hermes' httpx pool: CLOSE-WAIT), and
    // systemd-socket-proxyd counts it as live, so the socket-activated unit never idled out.
    res.setHeader("Connection", "close");
    let url;
    try {
      url = new URL(req.url ?? "/", "http://localhost");
    } catch {
      return res.writeHead(400).end();
    }
    if (url.pathname === "/health") return res.writeHead(200).end("ok\n");
    if (auth && url.pathname.startsWith("/.well-known/oauth-protected-resource"))
      return res.writeHead(200, { "Content-Type": "application/json" }).end(JSON.stringify(auth.metadata));
    if (auth && /\/\.well-known\/(oauth-authorization-server|openid-configuration)(\/|$)/.test(url.pathname)) {
      try {
        return res.writeHead(200, { "Content-Type": "application/json" }).end(await auth.serverMetadata());
      } catch (e) {
        console.error(`aperture-codemode: ${e.message}`);
        return res.writeHead(502).end();
      }
    }
    if (url.pathname !== "/mcp") return res.writeHead(404).end();
    if ((!auth && req.headers.origin !== undefined) || (hosts.size > 0 && !hosts.has(req.headers.host)))
      return res.writeHead(403).end();
    if (auth) {
      const refusal = await auth.check(req);
      if (refusal) return res.writeHead(401, refusal).end();
    }
    if (req.method !== "POST") return res.writeHead(405, { Allow: "POST" }).end();
    try {
      // A public caller does not pick its name.
      const client = (auth ? null : url.searchParams.get("client")) ?? defaultClient;
      const build = () => buildServer(upstream, log, client, 10_000, { approvals, askClients });
      await toNodeHandler(
        {
          fetch: async (request) => {
            if (approvals && !askClients) logClient(log, client, request.clone());
            // 2025 clients keep plain JSON answers; the SDK's own fallback would stream them.
            if (!(await isLegacyRequest(request)))
              return createMcpHandler(build, { legacy: "reject", onerror: failed }).fetch(request);
            const server = await build();
            const transport = new WebStandardStreamableHTTPServerTransport({
              sessionIdGenerator: undefined,
              enableJsonResponse: true,
            });
            res.on("close", () => {
              transport.close();
              server.close();
            });
            await server.connect(transport);
            return transport.handleRequest(request);
          },
        },
        { onerror: failed },
      )(req, res);
    } catch (e) {
      failed(e);
      if (!res.headersSent) res.writeHead(500).end();
    }
  });
}

if (import.meta.main && process.env.CODEMODE_SERVE === "direct") {
  const directs = directConnectors(JSON.parse(process.env.CODEMODE_DIRECT || "{}"), {
    dir: process.env.STATE_DIRECTORY || null,
  });
  const host = process.env.CODEMODE_HTTP_HOST || "127.0.0.1";
  const port = Number(process.env.CODEMODE_HTTP_PORT);
  serveDirect(directs, readSecret("CODEMODE_DIRECT_TOKEN")).listen(port, host, () =>
    console.error(`aperture-codemode: serving ${directs.map((d) => d.id).join(", ")} at http://${host}:${port}/direct/<id>`),
  );
} else if (import.meta.main) {
  const url = process.env.APERTURE_MCP_URL;
  if (!url) {
    console.error("aperture-codemode: APERTURE_MCP_URL is required");
    process.exit(2);
  }
  const listed = (name) => (process.env[name] ?? "").split(",").map((s) => s.trim()).filter(Boolean);
  const logFile =
    process.env.CODEMODE_LOG ??
    join(process.env.XDG_STATE_HOME || join(homedir(), ".local", "state"), "aperture-codemode", "calls.jsonl");
  const aperture = new Upstream(url, listed("CODEMODE_EXCLUDE"), listed("CODEMODE_INCLUDE"));
  const directs = directConnectors(JSON.parse(process.env.CODEMODE_DIRECT || "{}"), {
    dir: process.env.STATE_DIRECTORY || null,
  });
  const upstream = directs.length ? new Hub(aperture, directs) : aperture;
  const log = makeLogger(logFile === "off" ? null : logFile, Number.parseInt(process.env.CODEMODE_LOG_MODE || "600", 8));
  const [ask, tools, clients] = [listed("CODEMODE_ASK"), listed("CODEMODE_ASK_TOOLS"), listed("CODEMODE_ASK_CLIENTS")];
  const approvals = ask.length || tools.length || clients.length ? new Approvals(ask, { tools }) : null;
  const askClients = clients.length ? new Set(clients) : null;
  const port = process.env.CODEMODE_HTTP_PORT;
  if (port) {
    const host = process.env.CODEMODE_HTTP_HOST || "127.0.0.1";
    const allowed = listed("CODEMODE_HTTP_ALLOWED_HOSTS");
    const issuer = process.env.CODEMODE_OAUTH_ISSUER;
    if (issuer && !(process.env.CODEMODE_OAUTH_AUDIENCE && process.env.CODEMODE_OAUTH_RESOURCE)) {
      console.error("aperture-codemode: CODEMODE_OAUTH_ISSUER needs CODEMODE_OAUTH_AUDIENCE and CODEMODE_OAUTH_RESOURCE");
      process.exit(2);
    }
    const auth = issuer
      ? makeAuth({
          issuer,
          audiences: process.env.CODEMODE_OAUTH_AUDIENCE.split(",").map((s) => s.trim()).filter(Boolean),
          resource: process.env.CODEMODE_OAUTH_RESOURCE,
          jwksUrl: process.env.CODEMODE_OAUTH_JWKS_URL,
          issuerUrl: process.env.CODEMODE_OAUTH_ISSUER_URL || issuer,
          tokenEndpoint: process.env.CODEMODE_OAUTH_TOKEN_ENDPOINT,
        })
      : null;
    const defaultClient = process.env.CODEMODE_HTTP_CLIENT || "unknown";
    serveHttp(upstream, log, allowed, { auth, defaultClient, approvals, askClients }).listen(Number(port), host, () =>
      console.error(`aperture-codemode: serving http://${host}:${port}/mcp`),
    );
    // Warm the tool cache so the first client doesn't wait on the upstream listing.
    upstream.tools().catch((e) => console.error(`aperture-codemode: tool listing failed: ${e.message}`));
  } else {
    // A client that dies without closing us leaves stdin at EOF: exit instead of lingering
    // under PID 1 with the open upstream connection keeping the loop alive.
    process.stdin.on("end", () => process.exit(0));
    process.stdin.on("close", () => process.exit(0));
    serveStdio(() => buildServer(upstream, log, "unknown", Infinity, { approvals, askClients, stdio: true }), {
      onerror: (e) => console.error(`aperture-codemode: ${e.message}`),
    });
  }
}
