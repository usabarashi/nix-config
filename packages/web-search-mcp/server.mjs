#!/usr/bin/env node
// Minimal stdio MCP server for web search, spawned by llama-server
// (--mcp-servers-config) and by any other MCP client that speaks line-delimited
// JSON-RPC on stdio. No dependencies: Node builtins plus global fetch.
//
// Search goes through DuckDuckGo's HTML endpoint, which needs no key. It is a
// scrape, so it can break when the markup changes. The model supplies a query,
// not a destination: every request goes to that one origin, and redirects are
// refused rather than followed.

import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";

// The model's query is untrusted input, and the child runs with the server's
// privileges, so the response is capped by bytes rather than by what the page
// claims to be.
const MAX_BODY_BYTES = 4 * 1024 * 1024;
const FETCH_TIMEOUT_MS = 20000;
const SEARCH_ORIGIN = "https://html.duckduckgo.com";
const UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36";
const SUPPORTED_PROTOCOLS = ["2024-11-05"];

// Injected in tests; the default is the real implementation.
const deps = { fetch: (...a) => globalThis.fetch(...a) };

const TOOLS = [
  {
    name: "search",
    description: "Search the web. Returns titles, URLs and snippets.",
    inputSchema: {
      type: "object",
      properties: {
        query: { type: "string", description: "Search query" },
        max_results: { type: "integer", minimum: 1, maximum: 20, description: "Results to return (default 8)" },
      },
      required: ["query"],
      additionalProperties: false,
    },
  },
];

const ENTITIES = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " " };

function decode(text) {
  return text
    .replace(/&#(\d+);/g, (_, n) => String.fromCodePoint(Number(n)))
    .replace(/&#x([0-9a-f]+);/gi, (_, n) => String.fromCodePoint(parseInt(n, 16)))
    .replace(/&([a-z#0-9]+);/gi, (m, name) => ENTITIES[name] ?? m);
}

// Titles and snippets sit inside a single anchor, so joining their inline tags
// with a space would split words that the markup only styled.
function inlineText(html) {
  return decode(html.replace(/<[^>]+>/g, "")).replace(/\s+/g, " ").trim();
}

async function readCapped(res) {
  const declared = Number(res.headers.get("content-length") ?? "0");
  if (declared > MAX_BODY_BYTES) {
    await res.body?.cancel();
    throw new Error(`response too large (${declared} bytes, limit ${MAX_BODY_BYTES})`);
  }
  if (!res.body) return "";
  const reader = res.body.getReader();
  const chunks = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > MAX_BODY_BYTES) {
      await reader.cancel();
      throw new Error(`response too large (limit ${MAX_BODY_BYTES} bytes)`);
    }
    chunks.push(Buffer.from(value));
  }
  return new TextDecoder("utf-8", { fatal: false }).decode(Buffer.concat(chunks));
}

async function fetchSearchHtml(query) {
  const url = `${SEARCH_ORIGIN}/html/?q=${encodeURIComponent(query)}`;
  const res = await deps.fetch(url, {
    headers: { "user-agent": UA, accept: "text/html,application/xhtml+xml" },
    redirect: "manual",
    signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
  });
  if (res.status >= 300 && res.status < 400) {
    await res.body?.cancel();
    throw new Error(`${res.status} redirect refused (the search origin moved)`);
  }
  if (!res.ok) {
    await res.body?.cancel();
    throw new Error(`${res.status} ${res.statusText} for ${url}`);
  }
  return await readCapped(res);
}

function realUrl(href) {
  const h = decode(href);
  const m = h.match(/[?&]uddg=([^&]+)/);
  return m ? decodeURIComponent(m[1]) : h;
}

export async function search({ query, max_results = 8 }) {
  if (typeof query !== "string" || query.trim() === "") throw new Error("query is required");
  const html = await fetchSearchHtml(query);
  const linkRe = /<a[^>]+class="result__a"[^>]*href="([^"]+)"[^>]*>([\s\S]*?)<\/a>/g;
  const snippetRe = /<a[^>]+class="result__snippet"[^>]*>([\s\S]*?)<\/a>/g;
  const links = [...html.matchAll(linkRe)];
  const snippets = [...html.matchAll(snippetRe)];
  const limit = Math.min(Math.max(Number(max_results) || 8, 1), 20);
  const out = links.slice(0, limit).map((m, i) => {
    const title = inlineText(m[2]);
    const url = realUrl(m[1]);
    const snippet = snippets[i] ? inlineText(snippets[i][1]) : "";
    return `${i + 1}. ${title}\n   ${url}${snippet ? `\n   ${snippet}` : ""}`;
  });
  if (out.length === 0) {
    return "No results parsed. The search backend may have changed its markup.";
  }
  return out.join("\n\n");
}

// Echoing whatever the client asks for would advertise protocol versions this
// server does not implement.
export function negotiateVersion(requested) {
  return SUPPORTED_PROTOCOLS.includes(requested) ? requested : SUPPORTED_PROTOCOLS[0];
}

function makeWriter(out) {
  const send = (payload) => out.write(`${JSON.stringify(payload)}\n`);
  return {
    reply: (id, result) => send({ jsonrpc: "2.0", id, result }),
    fail: (id, code, message) => send({ jsonrpc: "2.0", id, error: { code, message } }),
  };
}

async function handle(msg, w) {
  const { id, method, params } = msg;
  if (id === undefined) return; // notification

  switch (method) {
    case "initialize":
      return w.reply(id, {
        protocolVersion: negotiateVersion(params?.protocolVersion),
        capabilities: { tools: {} },
        serverInfo: { name: "web-search", version: "1.2.0" },
      });
    case "ping":
      return w.reply(id, {});
    case "tools/list":
      return w.reply(id, { tools: TOOLS });
    case "tools/call": {
      const name = params?.name;
      if (name !== "search") return w.fail(id, -32602, `unknown tool: ${name}`);
      try {
        const text = await search(params?.arguments ?? {});
        return w.reply(id, { content: [{ type: "text", text }] });
      } catch (err) {
        return w.reply(id, { content: [{ type: "text", text: `error: ${err.message}` }], isError: true });
      }
    }
    default:
      return w.fail(id, -32601, `method not found: ${method}`);
  }
}

export function serve(input = process.stdin, output = process.stdout) {
  const w = makeWriter(output);
  const rl = createInterface({ input, crlfDelay: Infinity });
  rl.on("line", async (line) => {
    const trimmed = line.trim();
    if (!trimmed) return;
    let msg;
    try {
      msg = JSON.parse(trimmed);
    } catch {
      return w.fail(null, -32700, "parse error");
    }
    try {
      await handle(msg, w);
    } catch (err) {
      w.fail(msg?.id ?? null, -32603, err.message);
    }
  });
  return rl;
}

// Tests swap the network for stubs; the real process never calls this.
export function __setDeps(overrides) {
  Object.assign(deps, overrides);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  serve();
}
