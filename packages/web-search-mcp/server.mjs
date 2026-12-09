#!/usr/bin/env node
// Minimal stdio MCP server for web search, spawned by llama-server
// (--mcp-servers-config) and by any other MCP client that speaks line-delimited
// JSON-RPC on stdio. No dependencies: Node builtins plus global fetch.
//
// Search goes through DuckDuckGo's HTML endpoint, which needs no key. It is a
// scrape, so it can break when the markup changes; read_page is the fallback
// when a snippet is not enough.

import { createInterface } from "node:readline";
import { randomUUID } from "node:crypto";

const PROTOCOL_VERSION = "2024-11-05";
const UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36";
const MAX_PAGE_CHARS = 20000;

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
  {
    name: "read_page",
    description: "Fetch a web page and return its readable text.",
    inputSchema: {
      type: "object",
      properties: {
        url: { type: "string", description: "Absolute http(s) URL" },
        max_chars: { type: "integer", minimum: 200, maximum: MAX_PAGE_CHARS, description: "Truncate to this many characters" },
      },
      required: ["url"],
      additionalProperties: false,
    },
  },
];

const ENTITIES = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " ", "#39": "'" };

function decode(text) {
  return text
    .replace(/&#(\d+);/g, (_, n) => String.fromCodePoint(Number(n)))
    .replace(/&#x([0-9a-f]+);/gi, (_, n) => String.fromCodePoint(parseInt(n, 16)))
    .replace(/&([a-z#0-9]+);/gi, (m, name) => ENTITIES[name] ?? m);
}

function stripTags(html) {
  return decode(
    html
      .replace(/<(script|style|noscript)\b[^>]*>[\s\S]*?<\/\1>/gi, " ")
      .replace(/<br\s*\/?>/gi, "\n")
      .replace(/<\/(p|div|li|tr|h[1-6])>/gi, "\n")
      .replace(/<[^>]+>/g, " "),
  )
    .replace(/[ \t\u00a0]+/g, " ")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

// Titles and snippets sit inside a single anchor, so joining their inline tags
// with a space would split words that the markup only styled.
function inlineText(html) {
  return decode(html.replace(/<[^>]+>/g, ""))
    .replace(/\s+/g, " ")
    .trim();
}

async function fetchText(url, init = {}) {
  const res = await fetch(url, {
    ...init,
    headers: { "user-agent": UA, accept: "text/html,application/xhtml+xml", ...(init.headers ?? {}) },
    redirect: "follow",
    signal: AbortSignal.timeout(20000),
  });
  if (!res.ok) throw new Error(`${res.status} ${res.statusText} for ${url}`);
  return await res.text();
}

function realUrl(href) {
  const h = decode(href);
  const m = h.match(/[?&]uddg=([^&]+)/);
  return m ? decodeURIComponent(m[1]) : h;
}

async function search({ query, max_results = 8 }) {
  const html = await fetchText(`https://html.duckduckgo.com/html/?q=${encodeURIComponent(query)}`);
  const linkRe = /<a[^>]+class="result__a"[^>]*href="([^"]+)"[^>]*>([\s\S]*?)<\/a>/g;
  const snippetRe = /<a[^>]+class="result__snippet"[^>]*>([\s\S]*?)<\/a>/g;
  const links = [...html.matchAll(linkRe)];
  const snippets = [...html.matchAll(snippetRe)];
  const out = links.slice(0, max_results).map((m, i) => {
    const title = inlineText(m[2]);
    const url = realUrl(m[1]);
    const snippet = snippets[i] ? inlineText(snippets[i][1]) : "";
    return `${i + 1}. ${title}\n   ${url}${snippet ? `\n   ${snippet}` : ""}`;
  });
  if (out.length === 0) {
    return "No results parsed. The search backend may have changed its markup; try read_page on a known URL.";
  }
  return out.join("\n\n");
}

async function readPage({ url, max_chars = 8000 }) {
  const u = new URL(url);
  if (u.protocol !== "http:" && u.protocol !== "https:") throw new Error("only http(s) URLs are supported");
  const text = stripTags(await fetchText(u.href));
  const cap = Math.min(max_chars, MAX_PAGE_CHARS);
  return text.length > cap ? `${text.slice(0, cap)}\n\n[truncated at ${cap} characters]` : text;
}

const HANDLERS = { search, read_page: readPage };

function reply(id, result) {
  process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", id, result })}\n`);
}

function fail(id, code, message) {
  process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", id, error: { code, message } })}\n`);
}

async function handle(msg) {
  const { id, method, params } = msg;
  if (id === undefined) return; // notification

  switch (method) {
    case "initialize":
      return reply(id, {
        protocolVersion: params?.protocolVersion ?? PROTOCOL_VERSION,
        capabilities: { tools: {} },
        serverInfo: { name: "web-search", version: "1.0.0" },
      });
    case "ping":
      return reply(id, {});
    case "tools/list":
      return reply(id, { tools: TOOLS });
    case "tools/call": {
      const name = params?.name;
      const handler = HANDLERS[name];
      if (!handler) return fail(id, -32602, `unknown tool: ${name}`);
      try {
        const text = await handler(params?.arguments ?? {});
        return reply(id, { content: [{ type: "text", text }] });
      } catch (err) {
        return reply(id, { content: [{ type: "text", text: `error: ${err.message}` }], isError: true });
      }
    }
    default:
      return fail(id, -32601, `method not found: ${method}`);
  }
}

const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on("line", async (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let msg;
  try {
    msg = JSON.parse(trimmed);
  } catch {
    return fail(null, -32700, "parse error");
  }
  try {
    await handle(msg);
  } catch (err) {
    fail(msg?.id ?? null, -32603, err.message);
  }
});
