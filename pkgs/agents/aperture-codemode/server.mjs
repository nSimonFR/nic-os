#!/usr/bin/env node
// Code Mode over Aperture's MCP gateway: two tools (search, execute) instead of ~400.
// Env: APERTURE_MCP_URL (required), CODEMODE_EXCLUDE (comma-separated tool names to hide),
// CODEMODE_INCLUDE (comma-separated: expose only these),
// CODEMODE_SEND_MESSAGE=1 (add the messaging_send_message tool; over HTTP, `?send=1` per client),
// CODEMODE_LOG (JSONL call log; default $XDG_STATE_HOME/aperture-codemode/calls.jsonl, "off" disables),
// CODEMODE_HTTP_PORT (serve stateless Streamable HTTP on CODEMODE_HTTP_HOST:port/mcp instead of
// stdio, so every client shares one process, one upstream connection and one tool cache),
// CODEMODE_HTTP_ALLOWED_HOSTS (comma-separated Host values accepted over HTTP; all if unset),
// CODEMODE_HTTP_CLIENT (call-log client name when the URL has no `?client=`),
// CODEMODE_OAUTH_ISSUER + CODEMODE_OAUTH_AUDIENCE (comma-separated) + CODEMODE_OAUTH_RESOURCE
// (internet-facing instance: /mcp needs a user's access token from that issuer; see makeAuth),
// CODEMODE_OAUTH_JWKS_URL (where to fetch the issuer's keys; default from its discovery),
// CODEMODE_OAUTH_ISSUER_URL (where to fetch the issuer's metadata; default the issuer),
// CODEMODE_OAUTH_TOKEN_ENDPOINT (token_endpoint advertised in the served metadata),
// CODEMODE_T3_MCP_URL + CODEMODE_T3_TOKEN_FILE (also expose a T3 Code server's MCP tools as
// `t3_*`, with the bearer token read from that file; see Upstreams).
import { createPublicKey, randomUUID, verify as verifySignature } from "node:crypto";
import { createServer } from "node:http";
import { appendFileSync, chmodSync, mkdirSync, readFileSync, renameSync, statSync } from "node:fs";
import { registerHooks } from "node:module";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport, StreamableHTTPError } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { z } from "zod";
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
 */
export function makeLogger(file) {
  if (!file) return () => {};
  return (entry) => {
    try {
      mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
      try {
        // A file that already existed keeps its mode: narrow it before writing code and inputs.
        chmodSync(file, 0o600);
        if (statSync(file).size > LOG_MAX_BYTES) renameSync(file, `${file}.1`);
      } catch (e) {
        if (e.code !== "ENOENT") throw e;
      }
      appendFileSync(file, `${JSON.stringify({ ts: new Date().toISOString(), ...entry })}\n`, { mode: 0o600 });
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
// A renewed bearer token: drop the connection so the next one re-reads the token file.
const unauthorized = (error) => error instanceof StreamableHTTPError && error.code === 401;

export class Upstream {
  /** `tokenFile`: a bearer token sent with every request, re-read on each new connection. */
  constructor(url, exclude = [], include = [], { tokenFile } = {}) {
    this.url = url;
    this.exclude = new Set(exclude);
    this.include = new Set(include);
    this.tokenFile = tokenFile;
    this.cache = null;
    this.connection = null;
  }

  transport() {
    const requestInit = this.tokenFile
      ? { headers: { Authorization: `Bearer ${readFileSync(this.tokenFile, "utf8").trim()}` } }
      : undefined;
    return new StreamableHTTPClientTransport(new URL(this.url), { requestInit });
  }

  async withClient(operation) {
    if (!this.connection) {
      const client = new Client({ name: "aperture-codemode", version: "0.1.0" });
      let ready;
      try {
        ready = client.connect(this.transport());
      } catch (error) {
        ready = Promise.reject(error);
      }
      this.connection = { client, ready, inFlight: 0 };
    }
    const connection = this.connection;
    connection.inFlight++;
    let connected = false;
    try {
      await connection.ready;
      connected = true;
      return await operation(connection.client, connection);
    } catch (error) {
      if (this.connection === connection && (!connected || sessionExpired(error) || unauthorized(error))) {
        this.connection = null;
        this.cache = null;
        this.listing = null;
      }
      throw error;
    } finally {
      // Let concurrent calls finish on the retired connection before closing it.
      if (--connection.inFlight === 0 && this.connection !== connection) {
        await connection.client.close().catch(() => {});
      }
    }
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
      let cursor;
      do {
        const page = await client.listTools(cursor ? { cursor } : undefined, { timeout: 120_000 });
        for (const t of page.tools) {
          if (this.exclude.has(t.name) || (this.include.size && !this.include.has(t.name))) continue;
          tools.set(sanitizeToolName(t.name), t);
        }
        cursor = page.nextCursor;
      } while (cursor);
      if (this.connection === connection) this.cache = { at: Date.now(), tools };
      return tools;
    });
  }

  async call(name, input) {
    const tool = (await this.tools()).get(name);
    if (!tool) throw new Error(`Unknown tool codemode.${name}; use search to find tool names`);
    return this.invoke(tool.name, input);
  }

  /** Calls an upstream tool by its real name, excluded or not: only server code passes one. */
  async invoke(upstreamName, input, retryCold = true) {
    const r = await this.withClient((client) =>
      client.callTool({ name: upstreamName, arguments: input }, undefined, { timeout: 120_000 }),
    );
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

/**
 * One tool namespace over several upstreams: the first is Aperture, unprefixed; any other
 * names its tools `<prefix>_<tool>` (a tool already named so keeps its name), so `search`
 * and `connectors` show it as one connector. Only the first upstream failing fails a
 * listing: a down extra server just leaves its tools out until it answers again.
 */
export class Upstreams {
  /** @param {{ upstream: Upstream, prefix?: string }[]} parts */
  constructor(parts) {
    this.parts = parts;
  }

  merge(listings) {
    const tools = new Map();
    listings.forEach((listing, i) => {
      const { upstream, prefix } = this.parts[i];
      for (const [key, t] of listing) {
        const name = prefix
          ? sanitizeToolName(t.name.startsWith(`${prefix}_`) ? t.name : `${prefix}_${t.name}`)
          : key;
        tools.set(name, { ...t, name, upstreamName: t.name, upstream });
      }
    });
    return tools;
  }

  async gather(method) {
    const settled = await Promise.allSettled(this.parts.map((p) => p.upstream[method]()));
    if (settled[0].status === "rejected") throw settled[0].reason;
    return this.merge(settled.map((r) => (r.status === "fulfilled" ? r.value : new Map())));
  }

  tools() {
    return this.gather("tools");
  }

  known() {
    return this.gather("known");
  }

  async call(name, input) {
    const tool = (await this.tools()).get(name);
    if (!tool) throw new Error(`Unknown tool codemode.${name}; use search to find tool names`);
    return tool.upstream.invoke(tool.upstreamName, input);
  }

  /** By real name, on the first upstream (Aperture): only server code passes one. */
  invoke(upstreamName, input) {
    return this.parts[0].upstream.invoke(upstreamName, input);
  }
}

const COLD_START_TIMEOUT = /request timeout/i;
const READ_ONLY = /^[a-z0-9]+_(?:[a-z0-9]+_)*?(?:get|list|search|find|read|query|check|fetch|describe|status)(?:_|$)/i;

const connectorOf = (name) => name.split("_")[0];

export function connectors(tools) {
  const counts = new Map();
  for (const t of tools.values()) counts.set(connectorOf(t.name), (counts.get(connectorOf(t.name)) ?? 0) + 1);
  return [...counts].map(([c, n]) => `${c} (${n})`).join(", ");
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
  { sendMessage = false } = {},
) {
  let known = "";
  try {
    // A cold upstream listing wakes sleeping connectors (30 s+): past listWaitMs the
    // description goes without the connector list rather than holding the client.
    const listed = upstream.known();
    listed.catch(() => {});
    const tools = await (listWaitMs === Infinity
      ? listed
      : Promise.race([
          listed,
          new Promise((_, no) => setTimeout(() => no(new Error("listing still running")), listWaitMs).unref()),
        ]));
    known = ` Connectors: ${connectors(tools)}.`;
  } catch (e) {
    console.error(`aperture-codemode: tool listing failed at start: ${e.message}`);
  }

  const server = new McpServer({ name: "aperture-codemode", version: "0.1.0" });
  // Over stateless HTTP only the initialize request carries clientInfo; the URL names the client.
  const clientName = () => server.server.getClientVersion()?.name ?? client;
  server.registerTool(
    "search",
    {
      description:
        "Find tools of Nico's self-hosted services (mail, calendar, finance, photos, notes, home…) " +
        "and get their TypeScript declarations for use in `execute`. Query with keywords, e.g. " +
        `"sure transactions" or "immich search".${known}`,
      inputSchema: {
        query: z.string().describe("Keywords; a connector name lists its tools first"),
        limit: z.number().int().min(1).max(30).optional().describe("Max tools returned (default 10)"),
      },
      annotations: { readOnlyHint: true },
    },
    async ({ query, limit }) => {
      log({ event: "search", client: clientName(), query });
      try {
        return text(search(await upstream.tools(), query, limit ?? 10));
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
        "QuickJS sandbox: no fetch, fs, require or timers; console.log output is returned. 120 s limit.",
      inputSchema: { code: z.string().describe("An async arrow function") },
    },
    async ({ code }) => {
      const run = randomUUID().slice(0, 8);
      const client = clientName();
      const started = Date.now();
      const out = await runSandbox(normalizeCode(code), async (tool, input) => {
        const t = Date.now();
        const entry = { event: "call", run, client, tool, input: clip(input, 500) };
        try {
          const result = await upstream.call(tool, input);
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
      const logs = out.logs.length ? `\n\nconsole:\n${out.logs.join("\n")}` : "";
      if (out.error) return text(`Error: ${out.error}${logs}`, true);
      return text(JSON.stringify(out.result, null, 2) + logs);
    },
  );

  // The one send tool, outside `execute` (which cannot reach it): the client's
  // confirmation hook matches this tool name and shows room and text verbatim.
  if (sendMessage) {
    server.registerTool(
      "messaging_send_message",
      {
        description:
          "Send a text message as Nico in one conversation (room_id from codemode.messaging_list_chats). " +
          "It goes out on the real network: the recipient sees it from Nico. Nico confirms each call.",
        inputSchema: { room_id: z.string(), text: z.string() },
        annotations: { destructiveHint: true, openWorldHint: true },
      },
      async (input) => {
        const entry = { event: "call", run: "send", client: clientName(), tool: "messaging_send_message" };
        const t = Date.now();
        try {
          const result = await upstream.invoke("messaging_send_message", input);
          log({ ...entry, input: clip(input, 500), ms: Date.now() - t, ok: true });
          return text(JSON.stringify(result, null, 2));
        } catch (e) {
          log({ ...entry, input: clip(input, 500), ms: Date.now() - t, ok: false, error: clip(e.message, 300) });
          return text(`send failed: ${e.message}`, true);
        }
      },
    );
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

/**
 * Stateless Streamable HTTP: a fresh McpServer per POST /mcp, all sharing `upstream`.
 * Stateless, so a restart (socket-activated idle exit) never strands a client's session.
 * `?client=<name>` labels the call log. GET /health answers for readiness probes.
 * DNS rebinding: a browser page must not drive the loopback listener, so a request with an
 * Origin (agents send none) or a Host outside `allowedHosts` (when given) gets 403.
 * With `auth` (makeAuth), /mcp instead needs a valid bearer token (a browser page has none,
 * so Origin no longer matters) and the protected-resource metadata is served for discovery.
 */
export function serveHttp(upstream, log = () => {}, allowedHosts = [], { auth = null, defaultClient = "unknown" } = {}) {
  const hosts = new Set(allowedHosts);
  return createServer(async (req, res) => {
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
      // A public caller picks neither its log label nor the send tool.
      const param = (name) => (auth ? null : url.searchParams.get(name));
      const server = await buildServer(upstream, log, param("client") ?? defaultClient, 10_000, {
        sendMessage: param("send") === "1",
      });
      const transport = new StreamableHTTPServerTransport({
        sessionIdGenerator: undefined,
        enableJsonResponse: true,
      });
      res.on("close", () => {
        transport.close();
        server.close();
      });
      await server.connect(transport);
      await transport.handleRequest(req, res);
    } catch (e) {
      console.error(`aperture-codemode: request failed: ${e.message}`);
      if (!res.headersSent) res.writeHead(500).end();
    }
  });
}

if (import.meta.main) {
  const url = process.env.APERTURE_MCP_URL;
  if (!url) {
    console.error("aperture-codemode: APERTURE_MCP_URL is required");
    process.exit(2);
  }
  const exclude = (process.env.CODEMODE_EXCLUDE ?? "").split(",").map((s) => s.trim()).filter(Boolean);
  const include = (process.env.CODEMODE_INCLUDE ?? "").split(",").map((s) => s.trim()).filter(Boolean);
  const logFile =
    process.env.CODEMODE_LOG ??
    join(process.env.XDG_STATE_HOME || join(homedir(), ".local", "state"), "aperture-codemode", "calls.jsonl");
  const aperture = new Upstream(url, exclude, include);
  const t3Url = process.env.CODEMODE_T3_MCP_URL;
  if (t3Url && !process.env.CODEMODE_T3_TOKEN_FILE) {
    console.error("aperture-codemode: CODEMODE_T3_MCP_URL needs CODEMODE_T3_TOKEN_FILE");
    process.exit(2);
  }
  const upstream = t3Url
    ? new Upstreams([
        { upstream: aperture },
        { upstream: new Upstream(t3Url, [], [], { tokenFile: process.env.CODEMODE_T3_TOKEN_FILE }), prefix: "t3" },
      ])
    : aperture;
  const log = makeLogger(logFile === "off" ? null : logFile);
  const port = process.env.CODEMODE_HTTP_PORT;
  if (port) {
    const host = process.env.CODEMODE_HTTP_HOST || "127.0.0.1";
    const allowed = (process.env.CODEMODE_HTTP_ALLOWED_HOSTS ?? "").split(",").map((s) => s.trim()).filter(Boolean);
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
    serveHttp(upstream, log, allowed, { auth, defaultClient }).listen(Number(port), host, () =>
      console.error(`aperture-codemode: serving http://${host}:${port}/mcp`),
    );
    // Warm the tool cache so the first client doesn't wait on the upstream listing.
    upstream.tools().catch((e) => console.error(`aperture-codemode: tool listing failed: ${e.message}`));
  } else {
    // A client that dies without closing us leaves stdin at EOF: exit instead of lingering
    // under PID 1 with the open upstream connection keeping the loop alive.
    process.stdin.on("end", () => process.exit(0));
    process.stdin.on("close", () => process.exit(0));
    const server = await buildServer(upstream, log, "unknown", Infinity, {
      sendMessage: process.env.CODEMODE_SEND_MESSAGE === "1",
    });
    await server.connect(new StdioServerTransport());
  }
}
