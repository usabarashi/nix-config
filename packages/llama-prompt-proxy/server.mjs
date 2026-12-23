#!/usr/bin/env node
// Reverse proxy for llama-server that injects a fresh system prompt on every
// request. The llama.cpp Web UI keeps its system message in browser localStorage,
// so a date written at server start goes stale; this proxy rewrites the request
// (and the /props default) using the current local date and time.
//
// Node builtins only, no npm dependencies.

import http from "node:http";
import { pathToFileURL } from "node:url";

const HOST = process.env.PROMPT_PROXY_HOST || "127.0.0.1";
const PORT = Number(process.env.PROMPT_PROXY_PORT || 18080);
const UPSTREAM = new URL(process.env.PROMPT_PROXY_UPSTREAM || "http://127.0.0.1:18081");
const MAX_BODY_BYTES = 32 * 1024 * 1024;

const DATE_LINE_RE =
  /Today is \d{4}-\d{2}-\d{2}\. The current time is approximately \d{2}:\d{2}\. Treat this as the current date and time for all references\.?/;

const SEARCH_BLOCK =
  "You have web search tools. For current or changing information (news, weather, prices, recent events, software versions) or any factual detail you are unsure about or that may have changed, you MUST call websearch_search before answering. Use websearch_read_page when the snippets are insufficient. Never answer such questions from memory alone and never claim you cannot search the web while websearch_search is available. Cite only sources you actually consulted, including the source URL(s) from the search results. For stable, well-established facts, answer directly. If a tool is unavailable or the evidence is insufficient, say what remains unverified rather than guessing.";

function pad(n) {
  return String(n).padStart(2, "0");
}

export function dateLine(now = new Date()) {
  return `Today is ${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())}. The current time is approximately ${pad(now.getHours())}:${pad(now.getMinutes())}. Treat this as the current date and time for all references.`;
}

export function dynamicSystemPrompt(now = new Date()) {
  return `${dateLine(now)}\n\n${SEARCH_BLOCK}`;
}

function hasWebSearchTool(body) {
  if (!Array.isArray(body?.tools)) return false;
  return body.tools.some((tool) => tool?.function?.name === "websearch_search");
}

function rewriteSystemContent(content, now) {
  if (typeof content !== "string") return content;
  let next = content;
  if (DATE_LINE_RE.test(next)) {
    next = next.replace(DATE_LINE_RE, dateLine(now));
  } else {
    next = `${dateLine(now)}\n\n${next}`;
  }
  if (!next.includes("MUST call websearch_search")) {
    next = `${next}\n\n${SEARCH_BLOCK}`;
  }
  return next;
}

export function injectDynamicSystem(body, now = new Date()) {
  if (!hasWebSearchTool(body) || !Array.isArray(body.messages)) return false;
  const first = body.messages[0];
  if (first && first.role === "system" && typeof first.content === "string") {
    first.content = rewriteSystemContent(first.content, now);
  } else {
    body.messages.unshift({ role: "system", content: dynamicSystemPrompt(now) });
  }
  return true;
}

export function rewritePropsSystemMessage(content, now = new Date()) {
  if (typeof content !== "string" || content.trim() === "") {
    return dynamicSystemPrompt(now);
  }
  // Preserve PLaMo's [plamo-translate] context and other custom system
  // messages; only refresh the default date/search prompt we generate.
  if (!DATE_LINE_RE.test(content) && !content.includes("websearch_search")) {
    return content;
  }
  return rewriteSystemContent(content, now);
}

export function rewriteProps(json, now = new Date()) {
  if (json && typeof json === "object") {
    if (json.ui_settings && typeof json.ui_settings === "object") {
      json.ui_settings.systemMessage = rewritePropsSystemMessage(json.ui_settings.systemMessage, now);
    }
    if (json.webui_settings && typeof json.webui_settings === "object") {
      json.webui_settings.systemMessage = rewritePropsSystemMessage(json.webui_settings.systemMessage, now);
    }
  }
  return json;
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    req.on("data", (chunk) => {
      total += chunk.length;
      if (total > MAX_BODY_BYTES) {
        reject(new Error("request body too large"));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => resolve(Buffer.concat(chunks)));
    req.on("error", reject);
  });
}

function readUpstreamBody(res) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    res.on("data", (chunk) => {
      total += chunk.length;
      if (total > MAX_BODY_BYTES) {
        reject(new Error("response body too large"));
        res.destroy();
        return;
      }
      chunks.push(chunk);
    });
    res.on("end", () => resolve(Buffer.concat(chunks)));
    res.on("error", reject);
  });
}

const LOCAL_ORIGINS = new Set([
  `http://127.0.0.1:${PORT}`,
  `http://localhost:${PORT}`,
  `http://[::1]:${PORT}`,
]);

export function rewriteOrigin(origin) {
  if (typeof origin !== "string" || origin === "") return origin;
  return LOCAL_ORIGINS.has(origin) ? `${UPSTREAM.protocol}//${UPSTREAM.host}` : origin;
}

function upstreamHeaders(req) {
  const headers = { ...req.headers, host: UPSTREAM.host };
  if (headers.origin) headers.origin = rewriteOrigin(headers.origin);
  return headers;
}

function proxyRequest(req, res, body) {
  const headers = upstreamHeaders(req);
  if (body !== undefined) {
    headers["content-length"] = String(body.length);
    delete headers["transfer-encoding"];
  }

  const upstreamReq = http.request(
    {
      hostname: UPSTREAM.hostname,
      port: UPSTREAM.port || 80,
      method: req.method,
      path: req.url,
      headers,
    },
    (upstreamRes) => {
      res.writeHead(upstreamRes.statusCode || 502, upstreamRes.headers);
      upstreamRes.pipe(res);
    },
  );

  upstreamReq.on("error", (err) => {
    if (!res.headersSent) {
      res.writeHead(502, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: `upstream error: ${err.message}` }));
    } else {
      res.destroy(err);
    }
  });

  const abortUpstream = () => upstreamReq.destroy();
  req.on("aborted", abortUpstream);
  res.on("close", () => {
    if (!res.writableEnded) abortUpstream();
  });
  if (body === undefined) req.pipe(upstreamReq);
  else upstreamReq.end(body);
}

async function handleProps(req, res) {
  const headers = upstreamHeaders(req);
  delete headers["accept-encoding"];
  const upstreamReq = http.request(
    {
      hostname: UPSTREAM.hostname,
      port: UPSTREAM.port || 80,
      method: "GET",
      path: req.url,
      headers,
    },
    async (upstreamRes) => {
      try {
        const raw = await readUpstreamBody(upstreamRes);
        const json = JSON.parse(raw.toString("utf8"));
        rewriteProps(json);
        const out = Buffer.from(JSON.stringify(json));
        const outHeaders = { ...upstreamRes.headers, "content-length": String(out.length) };
        delete outHeaders["transfer-encoding"];
        delete outHeaders["content-encoding"];
        res.writeHead(upstreamRes.statusCode || 200, outHeaders);
        res.end(out);
      } catch (err) {
        res.writeHead(502, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: `props rewrite failed: ${err.message}` }));
      }
    },
  );
  upstreamReq.on("error", (err) => {
    if (!res.headersSent) {
      res.writeHead(502, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: `upstream error: ${err.message}` }));
    } else {
      res.destroy(err);
    }
  });
  const abortUpstream = () => upstreamReq.destroy();
  req.on("aborted", abortUpstream);
  res.on("close", () => {
    if (!res.writableEnded) abortUpstream();
  });
  req.pipe(upstreamReq);
}

async function handle(req, res) {
  const url = new URL(req.url || "/", `http://${req.headers.host || "localhost"}`);

  if (req.method === "POST" && url.pathname === "/v1/chat/completions") {
    const raw = await readBody(req);
    let body = raw;
    try {
      const json = JSON.parse(raw.toString("utf8"));
      if (injectDynamicSystem(json)) body = Buffer.from(JSON.stringify(json));
    } catch {
      // Forward non-JSON bodies unchanged.
    }
    proxyRequest(req, res, body);
    return;
  }

  if (req.method === "GET" && url.pathname === "/props") {
    await handleProps(req, res);
    return;
  }

  proxyRequest(req, res);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const server = http.createServer((req, res) => {
    handle(req, res).catch((err) => {
      if (!res.headersSent) {
        res.writeHead(500, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: err.message }));
      } else {
        res.destroy(err);
      }
    });
  });
  server.listen(PORT, HOST, () => {
    console.log(`llama-prompt-proxy listening on http://${HOST}:${PORT} -> ${UPSTREAM.origin}`);
  });
  const shutdown = () => server.close(() => process.exit(0));
  process.on("SIGTERM", shutdown);
  process.on("SIGINT", shutdown);
}
