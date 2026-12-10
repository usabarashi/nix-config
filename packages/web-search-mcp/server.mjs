#!/usr/bin/env node
// Stdio MCP server for web search, spawned by llama-server
// (--mcp-servers-config). Node builtins only.
//
// Tavily is used when a key resolves; DuckDuckGo and Bing are scraped
// otherwise. All three are fixed origins, the model supplies only a query, and
// redirects are refused. read_page goes to Tavily too: a page the model names is
// never fetched from this machine.

import { createInterface } from "node:readline";
import { readFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { pathToFileURL } from "node:url";

// The child runs with the server's privileges, so the cap counts bytes read.
const MAX_BODY_BYTES = 4 * 1024 * 1024;
const FETCH_TIMEOUT_MS = 20000;
const DDG_ORIGIN = "https://html.duckduckgo.com";
const BING_ORIGIN = "https://www.bing.com";
const TAVILY_URL = "https://api.tavily.com/search";
const TAVILY_EXTRACT_URL = "https://api.tavily.com/extract";
const MAX_PAGE_CHARS = 20000;
// Holds a command to run, never the key itself.
const KEY_CMD_FILE = ".config/llama-server/tavily-key-cmd";
const KEYCHAIN_SERVICE = "tavily";
const UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36";
const SUPPORTED_PROTOCOLS = ["2024-11-05"];

const deps = {
  fetch: (...a) => globalThis.fetch(...a),
  run: (file, args) => execFileSync(file, args, { encoding: "utf8", timeout: 5000 }),
};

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
    description:
      "Fetch a public page and return its text. The URL is sent to Tavily, so do not submit private or signed URLs.",
    inputSchema: {
      type: "object",
      properties: {
        url: { type: "string", description: "http(s) URL to read" },
      },
      required: ["url"],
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

// Anchors style words with inline tags; joining those with a space would split them.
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

async function fetchSearchHtml(url) {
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
  return { html: await readCapped(res), status: res.status };
}

function realUrl(href) {
  const h = decode(href);
  const m = h.match(/[?&]uddg=([^&]+)/);
  return m ? decodeURIComponent(m[1]) : h;
}

function parseDuckDuckGo(html) {
  const linkRe = /<a[^>]+class="result__a"[^>]*href="([^"]+)"[^>]*>([\s\S]*?)<\/a>/g;
  const snippetRe = /<a[^>]+class="result__snippet"[^>]*>([\s\S]*?)<\/a>/g;
  const links = [...html.matchAll(linkRe)];
  const snippets = [...html.matchAll(snippetRe)];
  return links.map((m, i) => ({
    title: inlineText(m[2]),
    url: realUrl(m[1]),
    snippet: snippets[i] ? inlineText(snippets[i][1]) : "",
  }));
}

// Bing wraps every hit in a redirect: ...&u=a1<base64url of the target>.
function bingUrl(href) {
  const m = href.match(/[?&]u=a1([^&]+)/);
  if (!m) return href;
  const b64 = m[1].replace(/-/g, "+").replace(/_/g, "/");
  try {
    return Buffer.from(b64, "base64").toString("utf8");
  } catch {
    return href;
  }
}

function parseBing(html) {
  return html
    .split(/<li class="b_algo"/)
    .slice(1)
    .map((block) => {
      const link = block.match(/<h2[^>]*>\s*<a[^>]*href="([^"]+)"[^>]*>([\s\S]*?)<\/a>/);
      if (!link) return null;
      const para = block.match(/<p[^>]*>([\s\S]*?)<\/p>/);
      return {
        title: inlineText(link[2]),
        url: bingUrl(decode(link[1])),
        snippet: para ? inlineText(para[1]) : "",
      };
    })
    .filter(Boolean);
}

// Resolved per call; never stored in the repo, in Nix, or in a plain file.
function tavilyKey() {
  const direct = (process.env.TAVILY_API_KEY ?? "").trim();
  if (direct) return direct;

  const fromEnv = (process.env.TAVILY_KEY_CMD ?? "").trim();
  if (fromEnv) return runKeyCommand(fromEnv);

  try {
    const fromFile = readFileSync(`${process.env.HOME ?? ""}/${KEY_CMD_FILE}`, "utf8").trim();
    if (fromFile) return runKeyCommand(fromFile);
  } catch {
  }

  try {
    return deps.run("/usr/bin/security", ["find-generic-password", "-s", KEYCHAIN_SERVICE, "-w"]).trim() || null;
  } catch {
    return null;
  }
}

function runKeyCommand(command) {
  const out = deps.run("/bin/sh", ["-c", command]).trim();
  return out || null;
}

async function searchTavily(query, limit, key) {
  const res = await deps.fetch(TAVILY_URL, {
    method: "POST",
    headers: { authorization: `Bearer ${key}`, "content-type": "application/json" },
    body: JSON.stringify({ query, max_results: limit, search_depth: "basic" }),
    redirect: "error",
    signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
  });
  const text = await readCapped(res);
  if (!res.ok) throw new Error(`tavily ${res.status}: ${text.slice(0, 200)}`);
  const data = JSON.parse(text);
  return (data.results ?? []).map((r) => ({ title: r.title ?? "", url: r.url ?? "", snippet: r.content ?? "" }));
}

async function readTavilyPage(url, key) {
  const res = await deps.fetch(TAVILY_EXTRACT_URL, {
    method: "POST",
    headers: { authorization: `Bearer ${key}`, "content-type": "application/json" },
    body: JSON.stringify({ urls: [url] }),
    redirect: "error",
    signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
  });
  const text = await readCapped(res);
  if (!res.ok) throw new Error(`tavily ${res.status}: ${text.slice(0, 200)}`);
  const data = JSON.parse(text);
  const page = (data.results ?? [])[0];
  if (!page) {
    const why = (data.failed_results ?? [])[0]?.error ?? "no content";
    throw new Error(`tavily extract: ${why}`);
  }
  const content = (page.raw_content ?? "")
    .replace(/^!\[[^\]]*\]\([^)]*\)\s*$/gm, "")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
  if (!content) throw new Error("tavily extract: empty page");
  const clipped =
    content.length > MAX_PAGE_CHARS ? `${content.slice(0, MAX_PAGE_CHARS)}\n\n[truncated]` : content;
  return `${page.url || url}\n\n${clipped}`;
}

// Tavily receives whatever is submitted, so keep the obvious non-public cases
// out before the URL leaves this machine.
function publicUrl(raw) {
  if (typeof raw !== "string" || raw.length > 2048) {
    throw new Error("url must be an http(s) URL under 2048 characters");
  }
  let u;
  try {
    u = new URL(raw);
  } catch {
    throw new Error("url must be an http(s) URL under 2048 characters");
  }
  if (u.protocol !== "http:" && u.protocol !== "https:") {
    throw new Error("url must be an http(s) URL under 2048 characters");
  }
  if (u.username || u.password) throw new Error("url must not embed credentials");
  // A trailing dot is the DNS root, so check without it (localhost. still counts).
  const host = u.hostname.toLowerCase().replace(/\.+$/, "");
  if (!host.includes(".") || /\.(local|internal|localhost)$/.test(host) || /^[\d.]+$/.test(host)) {
    throw new Error("url must name a public host");
  }
  u.hostname = host;
  u.hash = "";
  return u.toString();
}

export async function readPage({ url }) {
  const target = publicUrl(url);
  const key = tavilyKey();
  if (!key) throw new Error("read_page needs a Tavily key (TAVILY_API_KEY, TAVILY_KEY_CMD, or the tavily Keychain item)");
  return readTavilyPage(target, key);
}

export async function search({ query, max_results = 8 }) {
  if (typeof query !== "string" || query.trim() === "") throw new Error("query is required");
  const limit = Math.min(Math.max(Number(max_results) || 8, 1), 20);
  const q = encodeURIComponent(query);
  const key = tavilyKey();
  const errors = [];

  if (key) {
    try {
      const items = await searchTavily(query, limit, key);
      if (items.length > 0) return formatResults(items, limit);
    } catch (err) {
      errors.push(err.message);
    }
  }

  const duck = await fetchSearchHtml(`${DDG_ORIGIN}/html/?q=${q}`);
  let items = parseDuckDuckGo(duck.html);
  let status = duck.status;
  let backend = "duckduckgo";

  // A throttled DuckDuckGo answers 202 with a bot check, so fall through.
  if (items.length === 0) {
    const bing = await fetchSearchHtml(`${BING_ORIGIN}/search?q=${q}`);
    const bingItems = parseBing(bing.html);
    if (bingItems.length > 0) {
      items = bingItems;
      status = bing.status;
      backend = "bing";
    }
  }

  if (items.length === 0) {
    const cause = errors.length > 0 ? `; tavily: ${errors[0]}` : "";
    return `No results parsed (last HTTP ${status}${cause}). The backends may be challenging this client or may have changed their markup; retry later.`;
  }
  return formatResults(items, limit);
}

function formatResults(items, limit) {
  return items
    .slice(0, limit)
    .map((r, i) => `${i + 1}. ${r.title}\n   ${r.url}${r.snippet ? `\n   ${r.snippet}` : ""}`)
    .join("\n\n");
}

// Echoing the request would advertise versions this server does not implement.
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
      const args = params?.arguments ?? {};
      if (name !== "search" && name !== "read_page") return w.fail(id, -32602, `unknown tool: ${name}`);
      try {
        const text = name === "search" ? await search(args) : await readPage(args);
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

export function __setDeps(overrides) {
  Object.assign(deps, overrides);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  serve();
}
