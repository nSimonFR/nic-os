import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
import { runSandbox } from "./sandbox.mjs";
import { mkdtempSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { generateKeyPairSync, sign } from "node:crypto";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { z } from "zod";
import {
  buildServer,
  Direct,
  directConnectors,
  Hub,
  makeAuth,
  makeLogger,
  search,
  serveDirect,
  serveHttp,
  Upstream,
} from "./server.mjs";

const echo = async (name, input) => ({ name, input });

function stubClient(upstream, client) {
  upstream.connection = { client, ready: Promise.resolve(), inFlight: 0 };
}

test("returns the function's value and console output", async () => {
  const r = await runSandbox(`async () => { console.log("hi", { a: 1 }); return [1, 2]; }`, echo);
  assert.deepEqual(r, { result: [1, 2], logs: ['hi {"a":1}'] });
});

test("chains tool calls", async () => {
  const r = await runSandbox(
    `async () => {
      const a = await codemode.first({ x: 1 });
      const [b, c] = await Promise.all([codemode.second(a), codemode.third()]);
      return [b.name, b.input.input.x, c.input];
    }`,
    echo,
  );
  assert.deepEqual(r.result, ["second", 1, {}]);
});

test("tool errors are catchable in the sandbox", async () => {
  const r = await runSandbox(
    `async () => { try { await codemode.boom({}); } catch (e) { return e.message; } }`,
    async () => {
      throw new Error("upstream said no");
    },
  );
  assert.equal(r.result, "upstream said no");
});

test("reports uncaught errors", async () => {
  const r = await runSandbox(`async () => { throw new TypeError("bad"); }`, echo);
  assert.match(r.error, /TypeError: bad/);
});

test("has no host access", async () => {
  const r = await runSandbox(
    `async () => [typeof fetch, typeof process, typeof require, typeof setTimeout]`,
    echo,
  );
  assert.deepEqual(r.result, ["undefined", "undefined", "undefined", "undefined"]);
});

test("stops a busy loop", async () => {
  const r = await runSandbox(`async () => { while (true) {} }`, echo, { timeoutMs: 300 });
  assert.match(r.error, /interrupted/i);
});

test("deep recursion is a sandbox error, not a host crash", async () => {
  const r = await runSandbox(`async () => { const f = (n) => f(n + 1) + 1; return f(0); }`, echo);
  assert.match(r.error, /stack overflow/);
  assert.equal((await runSandbox(`async () => 1`, echo)).result, 1);
});

test("stops a hung tool call", async () => {
  const r = await runSandbox(`async () => codemode.slow({})`, () => new Promise(() => {}), {
    timeoutMs: 300,
  });
  assert.match(r.error, /Timed out/);
});

test("search ranks by name and returns declarations", () => {
  const tools = new Map([
    ["sure_get_transactions", { name: "sure_get_transactions", description: "List transactions", inputSchema: { type: "object", properties: { from: { type: "string" } } } }],
    ["sure_get_accounts", { name: "sure_get_accounts", description: "List accounts", inputSchema: { type: "object" } }],
    ["mail_list_emails", { name: "mail_list_emails", description: "List emails", inputSchema: { type: "object" } }],
  ]);
  const out = search(tools, "sure transactions", 1);
  assert.match(out, /sure_get_transactions: \(input/);
  assert.doesNotMatch(out, /mail_list_emails/);
  assert.match(out, /1 more matches/);
  assert.match(search(tools, ""), /sure \(2\), mail \(1\)/);
});

test("a busy loop in a pending job is cut, and the next run still works", async () => {
  const r = await runSandbox(`async () => { await codemode.x({}); while (true) {} }`, echo, {
    timeoutMs: 300,
  });
  assert.match(r.error, /interrupted/i);
  assert.equal((await runSandbox(`async () => 1`, echo)).result, 1);
});

test("console output is capped", async () => {
  const r = await runSandbox(`async () => { for (let i = 0; i < 100; i++) console.log("x".repeat(1000)); }`, echo);
  assert.ok(r.logs.join("").length < 25_000);
});

test("empty console lines are capped too", async () => {
  const r = await runSandbox(`async () => { for (let i = 0; i < 100000; i++) console.log(); return "done"; }`, echo);
  assert.equal(r.result, "done");
  assert.ok(r.logs.length >= 19_000 && r.logs.length <= 20_001, `${r.logs.length} entries`);
});

test("an include list exposes only those tools", async () => {
  const up = new Upstream("http://unused", [], ["messaging_send_message"]);
  stubClient(up, {
    listTools: async () => ({
      tools: [
        { name: "messaging_send_message", description: "Send", inputSchema: { type: "object" } },
        { name: "messaging_read_chat", description: "Read", inputSchema: { type: "object" } },
      ],
    }),
    callTool: async ({ name }) => ({ content: [{ type: "text", text: JSON.stringify({ name }) }] }),
  });
  assert.deepEqual([...(await up.tools()).keys()], ["messaging_send_message"]);
  await assert.rejects(up.call("messaging_read_chat", {}), /Unknown tool/);
});

test("excluded tools are hidden and refused", async () => {
  const up = new Upstream("http://unused", ["mail_send_email"]);
  let listings = 0;
  stubClient(up, {
    listTools: async () => {
      listings++;
      return {
        tools: [
          { name: "mail_send_email", description: "Send an email", inputSchema: { type: "object" } },
          { name: "mail_list_emails", description: "List emails", inputSchema: { type: "object" } },
        ],
      };
    },
    callTool: async ({ name }) => ({ content: [{ type: "text", text: JSON.stringify({ name }) }] }),
  });
  await Promise.all([up.tools(), up.tools()]);
  assert.equal(listings, 1);
  await assert.rejects(up.call("mail_send_email", {}), /Unknown tool/);
  assert.doesNotMatch(search(await up.tools(), "send email"), /mail_send_email/);
  assert.deepEqual(await up.call("mail_list_emails", {}), { name: "mail_list_emails" });
});

async function apertureFixture(t) {
  let session;
  const fixture = { connections: 0, calls: 0, listings: 0, expire: () => { session = undefined; } };
  const server = createServer(async (req, res) => {
    if (req.method !== "POST") {
      res.writeHead(405).end();
      return;
    }
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const { id, method, params } = JSON.parse(Buffer.concat(chunks));
    if (method === "tools/call") fixture.calls++;
    const reply = (result, responseSession = session) => res
      .writeHead(200, { "Content-Type": "application/json", "Mcp-Session-Id": responseSession })
      .end(JSON.stringify({ jsonrpc: "2.0", id, result }));
    if (method === "initialize") {
      session = String(++fixture.connections);
      reply({
        protocolVersion: params.protocolVersion,
        capabilities: { tools: {} },
        serverInfo: { name: "fixture", version: "0" },
      });
    } else if (!session || req.headers["mcp-session-id"] !== session) {
      res.writeHead(404).end("session not found\n");
    } else if (method === "notifications/initialized") {
      res.writeHead(202).end();
    } else if (method === "tools/list") {
      const listedSession = session;
      fixture.listings++;
      await fixture.beforeList?.(listedSession);
      reply({ tools: [{ name: `fixture_tool_${listedSession}`, inputSchema: { type: "object" } }] }, listedSession);
    } else if (method === "tools/call") {
      reply({ content: [{ type: "text", text: "called" }] });
    }
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => {
    server.closeAllConnections();
    server.close();
  });
  fixture.url = `http://127.0.0.1:${server.address().port}/mcp`;
  return fixture;
}

test("an expired upstream session gets one shared reconnect during tool discovery", async (t) => {
  const aperture = await apertureFixture(t);
  const up = new Upstream(aperture.url);
  assert.deepEqual([...(await up.tools()).keys()], ["fixture_tool_1"]);
  aperture.expire();
  up.cache.at = 0;
  const listings = await Promise.all([up.tools(), up.tools(), up.tools()]);
  for (const listing of listings) assert.deepEqual([...listing.keys()], ["fixture_tool_2"]);
  assert.equal(aperture.connections, 2);
});

test("an expired session invalidates the tool cache without replaying a tool call", async (t) => {
  const aperture = await apertureFixture(t);
  const up = new Upstream(aperture.url);
  assert.deepEqual([...(await up.tools()).keys()], ["fixture_tool_1"]);
  aperture.expire();
  await assert.rejects(up.call("fixture_tool_1", {}), /session not found/);
  assert.equal(aperture.connections, 1);
  assert.equal(aperture.calls, 1);
  assert.equal(await up.call("fixture_tool_2", {}), "called");
  assert.equal(aperture.connections, 2);
  assert.equal(aperture.calls, 2);
});

test("new searches share a fresh listing while a retired listing finishes", { timeout: 5000 }, async (t) => {
  const aperture = await apertureFixture(t);
  const up = new Upstream(aperture.url);
  await up.tools();

  const oldStarted = Promise.withResolvers();
  const finishOld = Promise.withResolvers();
  const finishNew = Promise.withResolvers();
  aperture.beforeList = (session) => {
    if (session === "1") {
      oldStarted.resolve();
      return finishOld.promise;
    }
    return finishNew.promise;
  };
  t.after(() => {
    finishOld.resolve();
    finishNew.resolve();
  });

  up.cache.at = 0;
  const oldListing = up.tools();
  await oldStarted.promise;
  aperture.expire();
  await assert.rejects(up.withClient((client) => client.callTool({ name: "fixture_tool_1" })), /session not found/);

  const newListing = up.tools();
  finishOld.resolve();
  assert.deepEqual([...(await oldListing).keys()], ["fixture_tool_1"]);
  const concurrentListing = up.tools();
  finishNew.resolve();
  for (const listing of await Promise.all([newListing, concurrentListing])) {
    assert.deepEqual([...listing.keys()], ["fixture_tool_2"]);
  }
  assert.equal(aperture.connections, 2);
  assert.equal(aperture.listings, 3);
});

test("execute logs the run and each upstream call", async () => {
  const file = join(mkdtempSync(join(tmpdir(), "codemode-")), "calls.jsonl");
  const up = new Upstream("http://unused", []);
  stubClient(up, {
    listTools: async () => ({ tools: [{ name: "sure_get_accounts", inputSchema: { type: "object" } }] }),
    callTool: async () => ({ content: [{ type: "text", text: '{"accounts":[1,2]}' }] }),
  });
  const server = await buildServer(up, makeLogger(file));
  const [a, b] = InMemoryTransport.createLinkedPair();
  await server.connect(a);
  const client = new Client({ name: "test-client", version: "0" });
  await client.connect(b);
  const code = "async () => { await codemode.sure_get_accounts({ q: 1 }); return codemode.nope({}); }";
  const r = await client.callTool({ name: "execute", arguments: { code } });
  assert.equal(r.isError, true);
  const lines = readFileSync(file, "utf8").trim().split("\n").map((l) => JSON.parse(l));
  assert.deepEqual(
    lines.map((l) => [l.event, l.tool, l.ok, l.client]),
    [
      ["call", "sure_get_accounts", true, "test-client"],
      ["call", "nope", false, "test-client"],
      ["execute", undefined, false, "test-client"],
    ],
  );
  assert.equal(lines[0].input, '{"q":1}');
  assert.equal(lines[2].code, code);
  assert.equal(new Set(lines.map((l) => l.run)).size, 1);
  await client.close();
});

test("an existing log file is narrowed to 0600 before writing", () => {
  const file = join(mkdtempSync(join(tmpdir(), "codemode-")), "calls.jsonl");
  writeFileSync(file, "", { mode: 0o644 });
  makeLogger(file)({ event: "search", query: "x" });
  assert.equal(statSync(file).mode & 0o777, 0o600);
});

test("http mode: concurrent clients share one upstream listing, labelled by ?client=", async () => {
  const file = join(mkdtempSync(join(tmpdir(), "codemode-")), "calls.jsonl");
  const up = new Upstream("http://unused", []);
  let listings = 0;
  let release;
  const gate = new Promise((r) => (release = r));
  stubClient(up, {
    listTools: async () => {
      listings++;
      return { tools: [{ name: "sure_get_accounts", inputSchema: { type: "object" } }] };
    },
    // The first call waits until the second has finished: requests must not be serialized.
    callTool: async ({ arguments: a }) => {
      if (a.slow) await gate;
      else release();
      return { content: [{ type: "text", text: JSON.stringify(a) }] };
    },
  });
  const http = serveHttp(up, makeLogger(file));
  await new Promise((r) => http.listen(0, "127.0.0.1", r));
  const base = `http://127.0.0.1:${http.address().port}`;
  const connect = async (client) => {
    const c = new Client({ name: client, version: "0" });
    await c.connect(new StreamableHTTPClientTransport(new URL(`${base}/mcp?client=${client}`)));
    return c;
  };
  try {
    assert.equal(await (await fetch(`${base}/health`)).text(), "ok\n");
    const [a, b] = await Promise.all([connect("one"), connect("two")]);
    assert.deepEqual((await a.listTools()).tools.map((t) => t.name).sort(), ["execute", "search"]);
    const run = (c, slow) =>
      c.callTool({ name: "execute", arguments: { code: `async () => codemode.sure_get_accounts({ slow: ${slow} })` } });
    const [ra, rb] = await Promise.all([run(a, true), run(b, false)]);
    assert.deepEqual(JSON.parse(ra.content[0].text), { slow: true });
    assert.deepEqual(JSON.parse(rb.content[0].text), { slow: false });
    assert.equal(listings, 1);
    const clients = readFileSync(file, "utf8").trim().split("\n").map((l) => JSON.parse(l).client);
    assert.deepEqual([...new Set(clients)].sort(), ["one", "two"]);
    await Promise.all([a.close(), b.close()]);
  } finally {
    http.close();
  }
});

test("http mode refuses browser origins, foreign Hosts and bad request targets", async () => {
  const up = new Upstream("http://unused", []);
  stubClient(up, { listTools: async () => ({ tools: [] }) });
  const http = serveHttp(up, () => {}, ["127.0.0.1:8480"]);
  await new Promise((r) => http.listen(0, "127.0.0.1", r));
  const { port } = http.address();
  const { request } = await import("node:http");
  const status = (path, headers) =>
    new Promise((ok, no) => {
      const r = request({ host: "127.0.0.1", port, path, method: "POST", headers }, (res) => {
        res.resume();
        ok(res.statusCode);
      });
      r.on("error", no);
      r.end("{}");
    });
  try {
    assert.equal(await status("/mcp", { host: "evil.example:8480" }), 403);
    assert.equal(await status("/mcp", { host: "127.0.0.1:8480", origin: "http://evil.example" }), 403);
    assert.equal(await status("//", { host: "127.0.0.1:8480" }), 400);
    // Allowed Host, no Origin: reaches the MCP transport (which wants an Accept header).
    assert.notEqual(await status("/mcp", { host: "127.0.0.1:8480" }), 403);
    assert.equal(await (await fetch(`http://127.0.0.1:${port}/health`)).text(), "ok\n");
  } finally {
    http.close();
  }
});

test("a cold-start timeout is retried for a read and flagged for a write", async () => {
  const up = new Upstream("http://127.0.0.1:1/mcp");
  const names = ["nextcloud_nc_calendar_list_events", "nextcloud_nc_calendar_create_event"];
  up.tools = async () => new Map(names.map((n) => [n, { name: n }]));
  const asked = [];
  let cold = true;
  up.withClient = async () => {
    const r = cold
      ? { isError: true, content: [{ type: "text", text: "tool call failed: request timeout" }] }
      : { content: [{ type: "text", text: '"ok"' }] };
    asked.push(cold);
    cold = false;
    return r;
  };
  assert.equal(await up.call("nextcloud_nc_calendar_list_events", {}), "ok");
  assert.deepEqual(asked, [true, false]);
  asked.length = 0;
  cold = true;
  await assert.rejects(up.call("nextcloud_nc_calendar_create_event", {}), /may not have run/);
  assert.deepEqual(asked, [true]);
});

function sendFixture() {
  const up = new Upstream("http://unused", ["messaging_send_message"]);
  const sent = [];
  stubClient(up, {
    listTools: async () => ({
      tools: [
        { name: "messaging_send_message", description: "Send", inputSchema: { type: "object" } },
        { name: "messaging_list_chats", description: "List", inputSchema: { type: "object" } },
      ],
    }),
    callTool: async ({ name, arguments: a }) => {
      sent.push({ name, ...a });
      return { content: [{ type: "text", text: JSON.stringify({ event_id: "$e" }) }] };
    },
  });
  return { up, sent };
}

async function connectInMemory(server) {
  const [a, b] = InMemoryTransport.createLinkedPair();
  const c = new Client({ name: "test", version: "0" });
  await Promise.all([server.connect(a), c.connect(b)]);
  return c;
}

test("send_message is its own tool, only when asked, and execute still cannot send", async () => {
  const { up, sent } = sendFixture();
  const plain = await connectInMemory(await buildServer(up));
  assert.deepEqual((await plain.listTools()).tools.map((t) => t.name).sort(), ["execute", "search"]);

  const c = await connectInMemory(await buildServer(up, () => {}, "test", Infinity, { sendMessage: true }));
  const tools = (await c.listTools()).tools;
  assert.deepEqual(tools.map((t) => t.name).sort(), ["execute", "messaging_send_message", "search"]);
  assert.deepEqual(tools.find((t) => t.name === "messaging_send_message").inputSchema.required.sort(), [
    "room_id",
    "text",
  ]);

  const viaCode = await c.callTool({
    name: "execute",
    arguments: { code: `async () => codemode["messaging_" + "send_message"]({ room_id: "!r", text: "hi" })` },
  });
  assert.equal(viaCode.isError, true);
  assert.match(viaCode.content[0].text, /Unknown tool/);
  assert.deepEqual(sent, []);

  const r = await c.callTool({ name: "messaging_send_message", arguments: { room_id: "!r", text: "hi" } });
  assert.equal(r.isError, false);
  assert.deepEqual(sent, [{ name: "messaging_send_message", room_id: "!r", text: "hi" }]);
  await Promise.all([plain.close(), c.close()]);
});

test("http mode adds send_message only for ?send=1", async () => {
  const { up } = sendFixture();
  const http = serveHttp(up);
  await new Promise((r) => http.listen(0, "127.0.0.1", r));
  const names = async (query) => {
    const c = new Client({ name: "t", version: "0" });
    await c.connect(new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${http.address().port}/mcp${query}`)));
    const n = (await c.listTools()).tools.map((t) => t.name).sort();
    await c.close();
    return n;
  };
  try {
    assert.deepEqual(await names("?client=hermes"), ["execute", "search"]);
    assert.deepEqual(await names("?client=claude-code&send=1"), ["execute", "messaging_send_message", "search"]);
  } finally {
    http.close();
  }
});

test("a stdio server exits when its client goes away", { timeout: 60_000 }, async (t) => {
  // Upstream that keeps the client's GET event stream open, as Aperture does.
  const streams = [];
  const upstream = createServer(async (req, res) => {
    if (req.method === "GET") {
      res.writeHead(200, { "Content-Type": "text/event-stream", "Mcp-Session-Id": "s" });
      res.write(": open\n\n");
      streams.push(res);
      return;
    }
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const { id, method, params } = JSON.parse(Buffer.concat(chunks));
    if (id === undefined) return res.writeHead(202).end();
    const result =
      method === "initialize"
        ? { protocolVersion: params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "f", version: "0" } }
        : { tools: [] };
    res.writeHead(200, { "Content-Type": "application/json", "Mcp-Session-Id": "s" }).end(
      JSON.stringify({ jsonrpc: "2.0", id, result }),
    );
  });
  await new Promise((r) => upstream.listen(0, "127.0.0.1", r));
  t.after(() => {
    upstream.closeAllConnections();
    upstream.close();
  });
  const { spawn } = await import("node:child_process");
  const child = spawn(process.execPath, [new URL("./server.mjs", import.meta.url).pathname], {
    env: { ...process.env, APERTURE_MCP_URL: `http://127.0.0.1:${upstream.address().port}/mcp`, CODEMODE_LOG: "off" },
    stdio: ["pipe", "pipe", "ignore"],
  });
  t.after(() => child.kill("SIGKILL"));
  const exited = new Promise((r) => child.on("exit", r));
  child.stdin.write(
    `${JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "t", version: "0" } } })}\n`,
  );
  await new Promise((r) => child.stdout.once("data", r));
  while (streams.length === 0) await new Promise((r) => setTimeout(r, 50));
  child.stdin.end();
  const code = await Promise.race([exited, new Promise((r) => setTimeout(() => r("still running"), 5000))]);
  assert.equal(code, 0);
});

const ISSUER = "https://id.example";
const RESOURCE = "https://pi.example/chatgpt-mcp/mcp";
const { privateKey, publicKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
const jwks = { keys: [{ ...publicKey.export({ format: "jwk" }), kid: "k1", alg: "RS256" }] };
const b64 = (o) => Buffer.from(JSON.stringify(o)).toString("base64url");
function jwt(claims, { kid = "k1", key = privateKey, alg = "RS256", typ = "at+jwt" } = {}) {
  const head = `${b64({ alg, kid, typ })}.${b64(claims)}`;
  return `${head}.${sign("RSA-SHA256", Buffer.from(head), key).toString("base64url")}`;
}
const good = (over = {}) => ({ iss: ISSUER, aud: ["chatgpt"], sub: "u1", exp: Date.now() / 1000 + 600, ...over });
const AS_META = { issuer: ISSUER, authorization_endpoint: `${ISSUER}/authorize` };
const fakeFetch = async (url) => ({
  ok: true,
  json: async () => (url.endsWith("openid-configuration") ? { jwks_uri: `${ISSUER}/jwks` } : jwks),
  text: async () => JSON.stringify(AS_META),
});

test("oauth: accepts the issuer's token for the audience, refuses the rest", async () => {
  const auth = makeAuth({ issuer: ISSUER, audiences: ["chatgpt", RESOURCE], resource: RESOURCE, fetchImpl: fakeFetch });
  assert.equal((await auth.verify(jwt(good()))).sub, "u1");
  assert.equal((await auth.verify(jwt(good({ aud: RESOURCE })))).sub, "u1");
  const other = generateKeyPairSync("rsa", { modulusLength: 2048 }).privateKey;
  for (const [token, why] of [
    [jwt(good({ aud: "immich" })), /audience/],
    [jwt(good({ iss: "https://evil.example" })), /issuer/],
    [jwt(good({ exp: Date.now() / 1000 - 120 })), /expired/],
    [jwt(good(), { key: other }), /signature/],
    [jwt(good(), { kid: "nope" }), /unknown signing key/],
    [jwt(good(), { alg: "none" }), /alg none refused/],
    [jwt(good(), { typ: "JWT" }), /typ JWT refused/],
    [jwt(good({ sub: "client-chatgpt" })), /no user/],
    ["abc", /not a JWT/],
  ])
    await assert.rejects(auth.verify(token), why);
  assert.equal(auth.metadataUrl, "https://pi.example/.well-known/oauth-protected-resource/chatgpt-mcp/mcp");
});

test("oauth: token_endpoint replaced by the 443 proxy when set, untouched otherwise", async () => {
  const opts = { issuer: ISSUER, audiences: ["chatgpt"], resource: RESOURCE, fetchImpl: fakeFetch };
  assert.deepEqual(JSON.parse(await makeAuth(opts).serverMetadata()), AS_META);
  const tok = "https://pi.example/chatgpt-mcp/oauth/token";
  const meta = JSON.parse(await makeAuth({ ...opts, tokenEndpoint: tok }).serverMetadata());
  assert.deepEqual(meta, { ...AS_META, token_endpoint: tok });
});

test("oauth http: 401 with resource metadata without a valid token, MCP with one", async () => {
  const auth = makeAuth({ issuer: ISSUER, audiences: ["chatgpt", RESOURCE], resource: RESOURCE, fetchImpl: fakeFetch });
  const up = new Upstream("http://unused", []);
  stubClient(up, { listTools: async () => ({ tools: [] }) });
  const file = join(mkdtempSync(join(tmpdir(), "acm-")), "calls.jsonl");
  const http = serveHttp(up, makeLogger(file), [], { auth, defaultClient: "chatgpt" });
  await new Promise((r) => http.listen(0, "127.0.0.1", r));
  const base = `http://127.0.0.1:${http.address().port}`;
  try {
    const meta = await (await fetch(`${base}/.well-known/oauth-protected-resource/mcp`)).json();
    assert.deepEqual(meta.authorization_servers, [ISSUER]);
    // The paths ChatGPT probes on the MCP host (via the mux) all answer the issuer's metadata.
    for (const path of [
      "/mcp/.well-known/oauth-authorization-server",
      "/.well-known/oauth-authorization-server",
      "/.well-known/openid-configuration/mcp",
    ])
      assert.deepEqual(await (await fetch(`${base}${path}`)).json(), AS_META);
    assert.equal(meta.resource, RESOURCE);
    const bare = await fetch(`${base}/mcp`, { method: "POST", body: "{}" });
    assert.equal(bare.status, 401);
    assert.match(bare.headers.get("www-authenticate"), /resource_metadata="https:\/\/pi\.example\/\.well-known/);
    const bad = await fetch(`${base}/mcp`, { method: "POST", headers: { authorization: "Bearer x.y.z" }, body: "{}" });
    assert.match(bad.headers.get("www-authenticate"), /invalid_token/);
    const token = jwt(good());
    const c = new Client({ name: "openai-mcp", version: "0" });
    await c.connect(
      new StreamableHTTPClientTransport(new URL(`${base}/mcp?send=1`), {
        requestInit: { headers: { authorization: `Bearer ${token}`, origin: "https://chatgpt.com" } },
      }),
    );
    assert.deepEqual((await c.listTools()).tools.map((t) => t.name).sort(), ["execute", "search"]);
    await c.close();
  } finally {
    http.close();
  }
});

test("oauth: a down issuer is asked again only after a minute, cached keys keep working", async () => {
  let t = 0;
  let fetches = 0;
  let down = false;
  const flaky = async (url) => {
    fetches++;
    if (down) throw new Error("connection refused");
    return fakeFetch(url);
  };
  const auth = makeAuth({ issuer: ISSUER, audiences: ["chatgpt"], resource: RESOURCE, fetchImpl: flaky, now: () => t });
  t = 1_000_000_000_000;
  const token = jwt({ ...good(), exp: t / 1000 + 7200 });
  await auth.verify(token);
  down = true;
  const before = fetches;
  t += 3_700_000; // keys stale: one refresh attempt, which fails
  await auth.verify(token);
  await assert.rejects(auth.verify(jwt({ ...good(), exp: t / 1000 + 60 }, { kid: "other" })), /unknown signing key/);
  assert.equal(fetches - before, 1);
});

/** A sleepy app's MCP endpoint: counts what reaches it, wants `Bearer secret`. */
async function fakeApp() {
  const hits = { list: 0, call: 0, refused: 0 };
  let extra = false;
  let version = "1";
  const http = createServer(async (req, res) => {
    if (req.headers.authorization !== "Bearer secret") {
      hits.refused++;
      return res.writeHead(401).end();
    }
    const server = new McpServer({ name: "app", version });
    server.registerTool("get_accounts", { description: "List accounts", inputSchema: { page: z.number().optional() } },
      async (a) => {
        hits.call++;
        return { content: [{ type: "text", text: JSON.stringify({ accounts: [1], ...a }) }] };
      });
    if (extra) server.registerTool("get_budget", { description: "Budget" }, async () => ({ content: [] }));
    const transport = new StreamableHTTPServerTransport({ sessionIdGenerator: undefined, enableJsonResponse: true });
    const body = await new Promise((r) => {
      let b = "";
      req.on("data", (c) => (b += c)).on("end", () => r(b));
    });
    const msg = body ? JSON.parse(body) : undefined;
    if (msg?.method === "tools/list") hits.list++;
    res.on("close", () => {
      transport.close();
      server.close();
    });
    await server.connect(transport);
    await transport.handleRequest(req, res, msg);
  });
  await new Promise((r) => http.listen(0, "127.0.0.1", r));
  return {
    hits,
    url: `http://127.0.0.1:${http.address().port}/mcp`,
    http,
    addTool: () => (extra = true),
    upgrade: () => (version = "2"),
  };
}

test("direct: the list is fetched once, then served from disk; a call reaches the app by its own name", async () => {
  const app = await fakeApp();
  const file = join(mkdtempSync(join(tmpdir(), "codemode-")), "direct-sure.json");
  const headers = { Authorization: "Bearer secret" };
  try {
    const first = new Direct("sure", app.url, { headers, revision: "r1", file });
    assert.deepEqual([...(await first.tools()).keys()], ["sure_get_accounts"]);
    assert.equal(app.hits.list, 1);
    assert.equal(statSync(file).mode & 0o777, 0o600);

    // A restarted Code Mode (socket idle exit) lists nothing: the app stays asleep.
    const second = new Direct("sure", app.url, { headers, revision: "r1", file });
    const tools = await second.tools();
    assert.equal(tools.get("sure_get_accounts").description, "List accounts");
    assert.match(search(tools, "sure"), /sure_get_accounts: \(input/);
    assert.equal(app.hits.list, 1);
    assert.equal(app.hits.call, 0);

    assert.deepEqual(await second.call("sure_get_accounts", { page: 2 }), { accounts: [1], page: 2 });
    assert.equal(app.hits.call, 1);
    assert.equal(app.hits.list, 1);
    // No session or stream is left open to keep the app awake.
    assert.equal(second.connection, null);
    await assert.rejects(second.call("sure_nope", {}), /Unknown tool codemode\.sure_nope/);

    // A new revision (app or connector changed in Nix) lists again.
    app.addTool();
    const third = new Direct("sure", app.url, { headers, revision: "r2", file });
    assert.deepEqual([...(await third.tools()).keys()].sort(), ["sure_get_accounts", "sure_get_budget"]);
    assert.equal(app.hits.list, 2);
    assert.equal(app.hits.refused, 0);
    await Promise.all([first, second, third].map((d) => d.connection?.client.close()));
  } finally {
    app.http.close();
  }
});

test("direct: a day-old list is refreshed after a call, while the app is awake", async () => {
  const app = await fakeApp();
  const file = join(mkdtempSync(join(tmpdir(), "codemode-")), "direct-sure.json");
  writeFileSync(
    file,
    JSON.stringify({ revision: "r", at: Date.now() - 2 * 86_400_000, tools: [{ name: "get_accounts", inputSchema: { type: "object" } }] }),
  );
  const d = new Direct("sure", app.url, { headers: { Authorization: "Bearer secret" }, revision: "r", file });
  try {
    app.addTool();
    await d.tools();
    assert.equal(app.hits.list, 0);
    await d.call("sure_get_accounts", {});
    await d.refreshing;
    assert.equal(app.hits.list, 1);
    assert.ok((await d.tools()).has("sure_get_budget"));
    assert.ok(JSON.parse(readFileSync(file, "utf8")).at > Date.now() - 60_000);
    await d.connection?.client.close();
  } finally {
    app.http.close();
  }
});

test("direct: an app reporting a new version is re-listed after the call", async () => {
  const app = await fakeApp();
  const file = join(mkdtempSync(join(tmpdir(), "codemode-")), "direct-sure.json");
  const opts = { headers: { Authorization: "Bearer secret" }, revision: "r", file };
  try {
    await new Direct("sure", app.url, opts).tools();
    app.upgrade();
    app.addTool();
    const d = new Direct("sure", app.url, opts);
    await d.call("sure_get_accounts", {});
    await d.refreshing;
    assert.equal(app.hits.list, 2);
    assert.ok((await d.tools()).has("sure_get_budget"));
    assert.equal(JSON.parse(readFileSync(file, "utf8")).server.version, "2");
    // Same version, fresh list: a call lists nothing.
    await d.call("sure_get_accounts", {});
    assert.equal(d.refreshing, null);
    assert.equal(app.hits.list, 2);
  } finally {
    app.http.close();
  }
});

test("direct: a down app with no saved list is not retried by every search", async () => {
  const d = new Direct("sure", "http://127.0.0.1:1/mcp", {});
  await assert.rejects(d.tools(), /fetch failed|ECONNREFUSED/);
  await assert.rejects(d.tools(), /sure unavailable, retried later/);
});

test("direct: an unreachable app keeps its saved list", async () => {
  const file = join(mkdtempSync(join(tmpdir(), "codemode-")), "direct-sure.json");
  writeFileSync(file, JSON.stringify({ revision: "r", at: Date.now(), tools: [{ name: "get_accounts", inputSchema: { type: "object" } }] }));
  const d = new Direct("sure", "http://127.0.0.1:1/mcp", { revision: "r", file });
  await assert.rejects(d.call("sure_get_accounts", {}));
  assert.ok((await d.tools()).has("sure_get_accounts"));
});

test("hub: merges Aperture's tools with the direct ones and routes calls by connector", async () => {
  const up = new Upstream("http://unused", []);
  const called = [];
  stubClient(up, {
    listTools: async () => ({ tools: [{ name: "mail_list_emails", inputSchema: { type: "object" } }] }),
    callTool: async ({ name }) => {
      called.push(`aperture:${name}`);
      return { content: [{ type: "text", text: "{}" }] };
    },
  });
  const d = new Direct("sure", "http://unused", {});
  d.cache = { at: Date.now(), server: { name: "app", version: "1" }, tools: d.named([{ name: "get_accounts", inputSchema: { type: "object" } }]) };
  stubClient(d, {
    callTool: async ({ name }) => {
      called.push(`direct:${name}`);
      return { content: [{ type: "text", text: "{}" }] };
    },
    getServerVersion: () => ({ name: "app", version: "1" }),
    close: async () => {},
  });
  const broken = new Direct("dawarich", "http://127.0.0.1:1/mcp", {});
  const hub = new Hub(up, [d, broken]);
  assert.deepEqual([...(await hub.tools()).keys()].sort(), ["mail_list_emails", "sure_get_accounts"]);
  await hub.call("sure_get_accounts", {});
  await hub.call("mail_list_emails", {});
  await hub.invoke("messaging_send_message", {});
  assert.deepEqual(called, ["direct:get_accounts", "aperture:mail_list_emails", "aperture:messaging_send_message"]);
});

test("direct connectors take Aperture's auth shapes, secrets from env or credentials", () => {
  const dir = mkdtempSync(join(tmpdir(), "creds-"));
  writeFileSync(join(dir, "RXRESUME_API_KEY"), "rx\n");
  // An env file loaded whole as one credential: only the named line is used.
  writeFileSync(join(dir, "env-0"), 'OTHER=x\nexport MCP_API_TOKEN="s"\n');
  const spec = {
    sure: { url: "http://a/mcp", auth: { type: "bearer_token", secret: "env:MCP_API_TOKEN" } },
    rxresume: { url: "http://b/mcp", auth: { type: "api_key", secret: "env:RXRESUME_API_KEY", name: "x-api-key", in: "header" } },
    freereps: { url: "http://c/mcp", tools: ["get_workouts"] },
    dawarich: { url: "http://d/mcp", auth: { type: "bearer_token", secret: "env:DAWARICH_API_KEY" } },
  };
  const out = directConnectors(spec, { env: { CREDENTIALS_DIRECTORY: dir } });
  assert.deepEqual(
    out.map((d) => [d.id, d.headers]),
    [
      ["sure", { Authorization: "Bearer s" }],
      ["rxresume", { "x-api-key": "rx" }],
      ["freereps", {}],
    ],
  );
  const freereps = out[2];
  freereps.cache = { at: 0, tools: freereps.named([{ name: "get_workouts" }, { name: "delete_everything" }]) };
  assert.deepEqual([...freereps.cache.tools.keys()], ["freereps_get_workouts"]);
  // The saved list is tied to the connector's own entry.
  const again = directConnectors({ ...spec, freereps: { ...spec.freereps, tools: [] } }, { env: { CREDENTIALS_DIRECTORY: dir } });
  assert.equal(again[0].revision, out[0].revision);
  assert.notEqual(again[2].revision, out[2].revision);
});

test("serveDirect: Aperture lists a direct connector from disk and calls it by the app's names", async () => {
  const app = await fakeApp();
  const file = join(mkdtempSync(join(tmpdir(), "codemode-")), "direct-sure.json");
  writeFileSync(
    file,
    JSON.stringify({
      revision: "r",
      at: Date.now(),
      tools: [
        { name: "get_accounts", description: "List accounts", inputSchema: { type: "object" } },
        { name: "delete_all", inputSchema: { type: "object" } },
      ],
    }),
  );
  const sure = new Direct("sure", app.url, {
    headers: { Authorization: "Bearer secret" },
    include: ["get_accounts"],
    revision: "r",
    file,
  });
  const http = serveDirect([sure], "tok");
  await new Promise((r) => http.listen(0, "127.0.0.1", r));
  const base = `http://127.0.0.1:${http.address().port}`;
  try {
    const post = (path, auth) =>
      fetch(`${base}${path}`, {
        method: "POST",
        headers: { "Content-Type": "application/json", Accept: "application/json, text/event-stream", ...(auth && { Authorization: auth }) },
        body: "{}",
      });
    assert.equal((await post("/direct/sure")).status, 401);
    assert.equal((await post("/direct/sure", "Bearer nope")).status, 401);
    assert.equal((await post("/direct/other", "Bearer tok")).status, 404);
    assert.equal((await post("/mcp", "Bearer tok")).status, 404);

    const client = new Client({ name: "aperture", version: "1" });
    await client.connect(
      new StreamableHTTPClientTransport(new URL(`${base}/direct/sure`), {
        requestInit: { headers: { Authorization: "Bearer tok" } },
      }),
    );
    const { tools } = await client.listTools();
    // The grant applies, names are the app's own (Aperture adds `sure_`), and the app sleeps.
    assert.deepEqual(tools.map((t) => [t.name, t.description]), [["get_accounts", "List accounts"]]);
    assert.equal(app.hits.list, 0);

    const r = await client.callTool({ name: "get_accounts", arguments: { page: 3 } });
    assert.deepEqual(JSON.parse(r.content[0].text), { accounts: [1], page: 3 });
    assert.equal(app.hits.call, 1);
    const refused = await client.callTool({ name: "delete_all", arguments: {} });
    assert.equal(refused.isError, true);
    assert.equal(app.hits.call, 1);
    await client.close();
    await sure.refreshing;
  } finally {
    http.close();
    app.http.close();
  }
});

test("a built server is collectable at once: no pending listWaitMs timer holds it", async () => {
  const { setFlagsFromString } = await import("node:v8");
  const { runInNewContext } = await import("node:vm");
  setFlagsFromString("--expose-gc");
  const gc = runInNewContext("gc");
  const up = { known: async () => new Map([["a_b", { name: "a_b" }]]) };
  const ref = new WeakRef(await buildServer(up, () => {}, "test", 10_000));
  await new Promise((r) => setImmediate(r));
  gc();
  assert.equal(ref.deref(), undefined);
});

test("http mode closes each connection after its response (no half-open keep-alive)", async () => {
  const http = serveHttp({ known: async () => new Map() });
  await new Promise((r) => http.listen(0, "127.0.0.1", r));
  try {
    const r = await fetch(`http://127.0.0.1:${http.address().port}/health`);
    assert.equal(r.headers.get("connection"), "close");
  } finally {
    http.close();
  }
});

// An upstream that records every dispatch, behind a server with the read tools on.
async function readClient({ reads = true } = {}) {
  const calls = [];
  const up = new Upstream("http://unused", []);
  stubClient(up, {
    listTools: async () => ({ tools: [{ name: "mail_send_email", inputSchema: { type: "object" } }] }),
    callTool: async ({ name, arguments: input }) => {
      calls.push([name, input]);
      const results = {
        nextcloud_nc_calendar_list_calendars: {
          calendars: [{ name: "icloud-x", display_name: "Reminders" }, { name: "personal", display_name: "PERSO" }],
        },
        mail_get_emails_content: { emails: [{ email_id: "12", body: "hi", links: ["https://tracker"] }] },
        nextcloud_nc_calendar_list_todos: { todos: [{ uid: "u", summary: "s", due: null, href: "/dav/x", etag: "e" }] },
      };
      return { content: [{ type: "text", text: JSON.stringify(results[name] ?? {}) }] };
    },
  });
  const server = await buildServer(up, () => {}, "chatgpt", Infinity, { reads });
  const client = new Client({ name: "test", version: "1" });
  const [a, b] = InMemoryTransport.createLinkedPair();
  await server.connect(a);
  await client.connect(b);
  const call = (name, args = {}) => client.callTool({ name, arguments: args });
  return { client, call, calls };
}

test("read tools: off by default, and only they are annotated read-only beside search", async () => {
  const off = await readClient({ reads: false });
  assert.deepEqual((await off.client.listTools()).tools.map((t) => t.name), ["search", "execute"]);
  const { tools } = await (await readClient()).client.listTools();
  assert.deepEqual(
    tools.filter((t) => t.annotations?.readOnlyHint).map((t) => t.name),
    ["search", "read_mail_list", "read_mail_bodies", "read_nextcloud_todos", "read_nextcloud_events"],
  );
  assert.equal(tools.find((t) => t.name === "execute").annotations, undefined);
  for (const t of tools.filter((t) => t.name.startsWith("read_"))) assert.equal(t.inputSchema.additionalProperties, false);
});

test("read tools: each dispatches one fixed read with server-set arguments", async () => {
  const { call, calls } = await readClient();
  for (const r of [
    await call("read_mail_list", { account_name: "proton", seen: false, since: "2026-12-21T00:00:00+01:00" }),
    await call("read_nextcloud_todos", { list: "personal" }),
    await call("read_nextcloud_todos", { list: "reminders" }),
    await call("read_nextcloud_events", { start_date: "2026-12-22", end_date: "2026-12-23" }),
  ])
    assert.ok(!r.isError, r.content[0].text);
  const todos = await call("read_nextcloud_todos", { list: "personal" });
  assert.deepEqual(JSON.parse(todos.content[0].text), { todos: [{ uid: "u", summary: "s" }] });
  calls.splice(-1);
  const bodies = await call("read_mail_bodies", { account_name: "gmail", email_ids: ["12"] });
  assert.deepEqual(JSON.parse(bodies.content[0].text), { emails: [{ email_id: "12", body: "hi" }] });
  assert.deepEqual(calls, [
    ["mail_list_emails_metadata", { account_name: "proton", seen: false, since: "2026-12-21T00:00:00+01:00" }],
    ["nextcloud_nc_calendar_list_todos", { calendar_name: "personal", status: "NEEDS-ACTION" }],
    ["nextcloud_nc_calendar_list_calendars", {}],
    ["nextcloud_nc_calendar_list_todos", { calendar_name: "icloud-x", status: "NEEDS-ACTION" }],
    [
      "nextcloud_nc_calendar_list_events",
      { start_date: "2026-12-22", end_date: "2026-12-23", limit: 50, calendar_name: "personal", search_all_calendars: false },
    ],
    [
      "mail_get_emails_content",
      { account_name: "gmail", email_ids: ["12"], max_body_length: 4000, include_headers: [], mark_as_read: false },
    ],
  ]);
});

test("read tools: writes, unknown tools and extra or hostile arguments never reach upstream", async () => {
  const { call, calls } = await readClient();
  const mail = { account_name: "gmail", email_ids: ["1"] };
  const range = { start_date: "2026-12-22", end_date: "2026-12-23" };
  const refused = [
    ["mail_send_email", {}],
    ["mail_mark_emails_as_read", mail],
    ["mail_get_emails_content", { ...mail, mark_as_read: false }],
    ["nextcloud_nc_calendar_create_todo", { calendar_name: "personal", summary: "x" }],
    ["execute_read_only", { code: "async () => 1" }],
    // Seen: refused even as false, the server alone sets it.
    ["read_mail_bodies", { ...mail, mark_as_read: true }],
    ["read_mail_bodies", { ...mail, mark_as_read: false }],
    // Dynamic dispatch and injection through arguments.
    ["read_mail_bodies", { ...mail, tool: "mail_send_email" }],
    ["read_mail_bodies", { ...mail, __proto__x: 1 }],
    ["read_mail_bodies", { ...mail, email_ids: ["1 (BODY[])"] }],
    ["read_mail_bodies", { ...mail, email_ids: ["1:*"] }],
    ["read_mail_bodies", { ...mail, mailbox: "INBOX\r\nA STORE 1 +FLAGS \\Seen" }],
    ["read_mail_bodies", { ...mail, account_name: "other" }],
    ["read_mail_list", { account_name: "gmail", subject: "x\r\nA DELETE INBOX" }],
    ["read_nextcloud_todos", { list: "personal", status: "COMPLETED" }],
    ["read_nextcloud_todos", { list: "personal", calendar_name: "Dettes" }],
    ["read_nextcloud_todos", { list: "Dettes" }],
    ["read_nextcloud_todos", {}],
    ["read_nextcloud_events", { ...range, search_all_calendars: true }],
    ["read_nextcloud_events", { ...range, calendar_name: "other" }],
  ];
  for (const [name, args] of refused) {
    const r = await call(name, args);
    assert.equal(r.isError, true, `${name} ${JSON.stringify(args)}`);
  }
  assert.deepEqual(calls, []);
});

test("read tools: the sandbox cannot reach them, and execute still writes", async () => {
  const { call, calls } = await readClient();
  const r = await call("execute", { code: "async () => codemode.read_mail_bodies({})" });
  assert.match(r.content[0].text, /Unknown tool codemode\.read_mail_bodies/);
  await call("execute", { code: "async () => codemode.mail_send_email({ to: 1 })" });
  assert.deepEqual(calls, [["mail_send_email", { to: 1 }]]);
});

test("read tools over HTTP: behind the same auth, and no URL parameter turns them on", async () => {
  const post = async (opts, path) => {
    const http = serveHttp({ known: async () => new Map() }, () => {}, [], opts);
    await new Promise((r) => http.listen(0, "127.0.0.1", r));
    try {
      const r = await fetch(`http://127.0.0.1:${http.address().port}${path}`, {
        method: "POST",
        headers: { "Content-Type": "application/json", Accept: "application/json, text/event-stream" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list" }),
      });
      return [r.status, r.ok ? (await r.json()).result.tools.map((t) => t.name) : []];
    } finally {
      http.close();
    }
  };
  assert.deepEqual(await post({}, "/mcp?reads=1"), [200, ["search", "execute"]]);
  assert.equal((await post({ reads: true }, "/mcp"))[1].length, 6);
  const auth = { check: async () => ({ "WWW-Authenticate": "Bearer" }) };
  assert.deepEqual(await post({ reads: true, auth }, "/mcp"), [401, []]);
});
