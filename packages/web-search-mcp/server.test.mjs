// Deterministic tests for the web-search MCP server: no network.
// Run with: node --test packages/web-search-mcp/server.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { Readable } from "node:stream";
import { search, negotiateVersion, __setDeps, serve } from "./server.mjs";

const ORIGIN = "https://html.duckduckgo.com";
const MIB = 1024 * 1024;

function response(body, { status = 200, headers = {} } = {}) {
  const bytes = Buffer.from(body);
  return {
    status,
    ok: status >= 200 && status < 300,
    headers: new Headers({ "content-length": String(bytes.byteLength), ...headers }),
    body: Readable.toWeb(Readable.from([bytes])),
  };
}

// Streams chunks one at a time so the byte cap is crossed cumulatively, and
// records whether the reader cancelled the body.
function streamOf(chunks, onCancel) {
  let i = 0;
  return new ReadableStream({
    pull(controller) {
      if (i < chunks.length) controller.enqueue(Buffer.from(chunks[i++]));
      else controller.close();
    },
    cancel() {
      onCancel?.();
    },
  });
}

const RESULTS = [
  '<a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.org%2Fpage&amp;rut=1">Example <b>Title</b></a>',
  '<a class="result__snippet" href="#">A snippet with &amp; entity</a>',
].join("\n");

test("falls back to a supported protocol version", () => {
  assert.equal(negotiateVersion("2024-11-05"), "2024-11-05");
  assert.equal(negotiateVersion("1999-01-01"), "2024-11-05");
  assert.equal(negotiateVersion(undefined), "2024-11-05");
});

test("encodes the query into the fixed origin", async () => {
  const seen = [];
  __setDeps({
    fetch: async (url, init) => {
      seen.push({ url, redirect: init.redirect });
      return response(RESULTS);
    },
  });
  const query = "a&b #c 日本語 ?d=e";
  await search({ query, max_results: 1 });
  assert.equal(seen.length, 1);
  assert.equal(seen[0].redirect, "manual");
  const parsed = new URL(seen[0].url);
  assert.equal(parsed.origin, ORIGIN);
  assert.equal(parsed.pathname, "/html/");
  assert.equal(parsed.searchParams.get("q"), query);
});

test("refuses a redirect away from the search origin", async () => {
  __setDeps({ fetch: async () => response("", { status: 302, headers: { location: "http://127.0.0.1/secret" } }) });
  await assert.rejects(() => search({ query: "x" }), /redirect refused/);
});

test("caps the body by bytes when content-length understates it", async () => {
  let cancelled = false;
  __setDeps({
    fetch: async () => ({
      status: 200,
      ok: true,
      headers: new Headers({ "content-length": "1024" }), // understated
      // More chunks than the cap needs, so the reader cancels a stream that is
      // still open rather than one that already ran out.
      body: streamOf(Array.from({ length: 8 }, (_, i) => `${i}`.repeat(MIB)), () => {
        cancelled = true;
      }),
    }),
  });
  await assert.rejects(() => search({ query: "x" }), /response too large \(limit 4194304 bytes\)/);
  assert.equal(cancelled, true, "the reader must cancel the body once the cap is crossed");
});

test("accepts exactly the 4 MiB cap", async () => {
  const lead = '<a class="result__a" href="https://example.org/">ok</a>';
  __setDeps({
    fetch: async () => ({
      status: 200,
      ok: true,
      headers: new Headers(),
      body: streamOf([lead, " ".repeat(4 * MIB - lead.length)]),
    }),
  });
  const out = await search({ query: "x", max_results: 1 });
  assert.match(out, /example\.org/);
});

test("rejects the cap by a single byte", async () => {
  __setDeps({
    fetch: async () => ({
      status: 200,
      ok: true,
      headers: new Headers({ "content-length": "1024" }), // understated
      body: streamOf([`${"x".repeat(4 * MIB)}y`]),
    }),
  });
  await assert.rejects(() => search({ query: "x" }), /response too large \(limit 4194304 bytes\)/);
});

test("caps a body whose content-length is already over the limit", async () => {
  let cancelled = false;
  __setDeps({
    fetch: async () => ({
      status: 200,
      ok: true,
      headers: new Headers({ "content-length": String(5 * MIB) }),
      body: streamOf(["never read"], () => {
        cancelled = true;
      }),
    }),
  });
  await assert.rejects(() => search({ query: "x" }), /response too large/);
  assert.equal(cancelled, true);
});

test("rejects an empty query without calling the network", async () => {
  __setDeps({ fetch: async () => assert.fail("must not fetch") });
  await assert.rejects(() => search({ query: "  " }), /query is required/);
});

test("parses DuckDuckGo results and unwraps the redirect", async () => {
  __setDeps({ fetch: async () => response(RESULTS) });
  const out = await search({ query: "example", max_results: 3 });
  assert.match(out, /1\. Example Title/);
  assert.match(out, /https:\/\/example\.org\/page/);
  assert.match(out, /A snippet with & entity/);
});

test("clamps max_results to the tool schema bounds", async () => {
  const rows = Array.from({ length: 30 }, (_, i) => `<a class="result__a" href="https://example.org/${i}">r${i}</a>`).join("\n");
  __setDeps({ fetch: async () => response(rows) });
  const out = await search({ query: "x", max_results: 999 });
  assert.equal(out.split("\n\n").length, 20);
});

test("answers over stdio, matching replies by id", async () => {
  __setDeps({ fetch: async () => assert.fail("must not fetch") });
  const byId = new Map();
  let wake;
  const out = {
    write: (chunk) => {
      const msg = JSON.parse(chunk);
      byId.set(msg.id, msg);
      wake?.();
    },
  };
  const waitFor = async (id) => {
    while (!byId.has(id)) await new Promise((r) => (wake = r));
    return byId.get(id);
  };
  const fakeStdin = Readable.from([
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2099-12-31"}}\n',
    '{"jsonrpc":"2.0","id":2,"method":"nope"}\n',
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"read_page","arguments":{}}}\n',
    'not json\n',
  ]);
  serve(fakeStdin, out);

  const init = await waitFor(1);
  assert.equal(init.result.protocolVersion, "2024-11-05");
  assert.equal((await waitFor(2)).error.code, -32601);
  assert.equal((await waitFor(3)).error.code, -32602);
  assert.equal((await waitFor(null)).error.code, -32700);
});
