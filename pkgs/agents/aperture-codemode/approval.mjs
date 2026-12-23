// Nico's approval inside `execute`: a call to a guarded tool pauses the run, the MCP client
// shows him the question (an `input_required` result, MCP 2026-07-28), and the client's retry
// of the same `execute` carries his answer and resumes the run where it stopped.
// Fail closed: no, no answer, an app that cannot ask or a restart all mean the tool never runs.
import { randomUUID } from "node:crypto";
import { CLIENT_CAPABILITIES_META_KEY, inputRequired } from "@modelcontextprotocol/server";
import { z } from "zod";
import { StopRun } from "./sandbox.mjs";

// No field to fill: the app's own Accept and Deny buttons are the answer.
const NO_FIELDS = z.object({});
const MAX_SHOWN = 8_000;

/** The tool and its whole input, one field per line; control and bidi characters made visible. */
export function question(tool, input) {
  const lines = Object.entries(input && typeof input === "object" ? input : { input }).map(([k, v]) => {
    const s = typeof v === "string" ? v : JSON.stringify(v);
    return `${k}: ${s.replaceAll("\n", "\n    ")}`;
  });
  const all = lines.join("\n").replace(/[^\P{C}\n\t]/gu, "\uFFFD");
  const cut = all.length > MAX_SHOWN ? `\n… ${all.length - MAX_SHOWN} more characters NOT shown` : "";
  return `Allow ${tool}?\n\n${all.slice(0, MAX_SHOWN)}${cut}`;
}

/**
 * Whether this request's client can show a form. An empty `elicitation` means forms.
 * `connected`: what a 2025 client declared at `initialize`, for a connection that can carry the
 * question back to it (stdio). The SDK then asks it with a plain `elicitation/create`.
 */
export function canAsk(ctx, connected) {
  const elicitation = (ctx.mcpReq.envelope?.[CLIENT_CAPABILITIES_META_KEY] ?? connected)?.elicitation;
  return Boolean(elicitation && (elicitation.form || Object.keys(elicitation).length === 0));
}

/** One `execute`, which may span several requests. */
class Run {
  out = null;
  asks = [];
  #wake = Promise.withResolvers();

  constructor(code) {
    this.code = code;
  }

  changed() {
    this.#wake.resolve();
    this.#wake = Promise.withResolvers();
  }

  /** The next question to show, or null once the run is over. */
  async next() {
    while (!this.out && !this.asks.length) await this.#wake.promise;
    return this.out ? null : this.asks[0];
  }
}

export class Approvals {
  /**
   * `connectors`: whose tools are guarded, by their own labels (see `needed`).
   * `tools`: guarded whatever they say about themselves (mail_send_email calls itself harmless).
   */
  constructor(connectors, { tools = [], ttlMs = 10 * 60_000, maxWaiting = 5 } = {}) {
    Object.assign(this, { connectors: new Set(connectors), tools: new Set(tools), ttlMs, maxWaiting });
    this.waiting = new Map(); // question id → { run, ask }
  }

  /**
   * By the tool's own labels, with MCP's defaults: one that says nothing about itself may be
   * destructive. So may one missing from the listing (`tool` undefined): the call lists again.
   */
  needed(name, tool) {
    const names = [name, tool?.name ?? name];
    if (names.some((n) => this.tools.has(n))) return true;
    if (!names.some((n) => this.connectors.has(n.split("_")[0]))) return false;
    return tool?.annotations?.readOnlyHint !== true && tool?.annotations?.destructiveHint !== false;
  }

  /** Resolves when Nico approved; otherwise throws StopRun, which the model's code cannot catch. */
  async ask(run, tool, input, able) {
    if (!able)
      throw new StopRun(
        `${tool} needs Nico's approval, and this app did not say it can show him the question. It did not run.`,
      );
    if (this.waiting.size >= this.maxWaiting)
      throw new StopRun(`${tool} did not run: too many approvals are already waiting for Nico.`);
    const id = randomUUID();
    const { promise, resolve } = Promise.withResolvers();
    const ask = { id, message: question(tool, input), resolve };
    this.waiting.set(id, { run, ask });
    run.asks.push(ask);
    run.changed();
    const timer = setTimeout(() => resolve("expired"), this.ttlMs).unref();
    try {
      const verdict = await promise;
      if (verdict !== "approved") throw new StopRun(`${tool} did not run: approval ${verdict}. Do not retry unless Nico asks.`);
    } finally {
      clearTimeout(timer);
      this.waiting.delete(id);
      run.asks = run.asks.filter((a) => a !== ask);
    }
  }

  /** Starts `body(run)`, whose result ends the run and drops its open questions. */
  start(code, body) {
    const run = new Run(code);
    body(run)
      .catch((e) => ({ error: e.message, logs: [] }))
      .then((out) => {
        run.out = out;
        for (const ask of run.asks) ask.resolve("dropped, the code ended without waiting for it");
        run.changed();
      });
    return run;
  }

  /**
   * The paused run this request answers, or null for a new one. The id was made here, names one
   * question and works once; the rest of the request must be the `execute` Nico was asked about.
   */
  resume(ctx, code) {
    const id = ctx.mcpReq.requestState();
    if (id === undefined) return null;
    const found = this.waiting.get(id);
    if (!found) throw new Error("This approval was already used, or expired. Nothing more ran.");
    this.waiting.delete(id);
    const { run, ask } = found;
    const action = ctx.mcpReq.inputResponses?.approval?.action;
    // Apps answer "cancel" by themselves when they could not show the question.
    const verdict = action === "accept" ? "approved" : action === "decline" ? "refused by Nico" : "not given (closed, or never shown)";
    run.asks = run.asks.filter((a) => a !== ask);
    ask.resolve(run.code !== code ? "refused, the code changed" : verdict);
    return run;
  }

  /** The `execute` result that makes the client show the question. */
  request(ask) {
    return inputRequired({
      inputRequests: { approval: inputRequired.elicit({ message: ask.message, requestedSchema: NO_FIELDS }) },
      requestState: ask.id,
    });
  }
}
