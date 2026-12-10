// Run with: node --test packages/web-search-mcp/server.test.mjs
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { Readable } from "node:stream";
import { search, readPage, negotiateVersion, __setDeps, serve } from "./server.mjs";

// No test may reach the real key store: a Keychain key changes the backend.
beforeEach(() => {
  delete process.env.TAVILY_API_KEY;
  delete process.env.TAVILY_KEY_CMD;
  __setDeps({
    run: () => {
      throw new Error("no key configured in tests");
    },
  });
});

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

// One chunk per pull, so the byte cap is crossed cumulatively; records cancel().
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
      headers: new Headers({ "content-length": "1024" }),
      // More chunks than the cap needs, so the reader cancels an open stream.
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
      headers: new Headers({ "content-length": "1024" }),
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

test("uses Tavily when a key is configured", async () => {
  const seen = [];
  process.env.TAVILY_API_KEY = "tvly-test";
  __setDeps({
    fetch: async (url, init) => {
      seen.push({ url, headers: init.headers, body: JSON.parse(init.body) });
      return response(
        JSON.stringify({ results: [{ title: "Tavily hit", url: "https://example.org/t", content: "from tavily" }] }),
      );
    },
  });
  try {
    const out = await search({ query: "x", max_results: 2 });
    assert.match(out, /Tavily hit/);
    assert.match(out, /https:\/\/example\.org\/t/);
    assert.equal(seen.length, 1);
    assert.equal(seen[0].url, "https://api.tavily.com/search");
    assert.equal(seen[0].headers.authorization, "Bearer tvly-test");
    assert.equal(seen[0].body.search_depth, "basic");
  } finally {
    delete process.env.TAVILY_API_KEY;
  }
});

test("reads the key from a command without a plaintext file", async () => {
  const runs = [];
  __setDeps({
    run: (file, args) => {
      runs.push([file, args]);
      return "tvly-from-op\n";
    },
    fetch: async (url, init) => {
      assert.equal(init.headers.authorization, "Bearer tvly-from-op");
      return response(JSON.stringify({ results: [{ title: "hit", url: "https://example.org/", content: "c" }] }));
    },
  });
  process.env.TAVILY_KEY_CMD = "op read op://Private/Tavily/api-key";
  try {
    await search({ query: "x" });
    assert.deepEqual(runs[0], ["/bin/sh", ["-c", "op read op://Private/Tavily/api-key"]]);
  } finally {
    delete process.env.TAVILY_KEY_CMD;
  }
});

test("reads the key from the Keychain when no command is configured", async () => {
  const runs = [];
  __setDeps({
    run: (file, args) => {
      runs.push([file, args]);
      return "tvly-keychain";
    },
    fetch: async (url, init) => {
      assert.equal(init.headers.authorization, "Bearer tvly-keychain");
      return response(JSON.stringify({ results: [{ title: "k", url: "https://example.org/", content: "c" }] }));
    },
  });
  await search({ query: "x" });
  assert.deepEqual(runs[0], ["/usr/bin/security", ["find-generic-password", "-s", "tavily", "-w"]]);
});

test("uses the scrapes when no key source resolves", async () => {
  const runs = [];
  __setDeps({
    run: () => {
      runs.push(1);
      throw new Error("not found");
    },
    fetch: async () => response(RESULTS),
  });
  const out = await search({ query: "x", max_results: 1 });
  assert.match(out, /Example Title/);
  assert.equal(runs.length, 1);
});

test("falls back to the scrapes when Tavily fails", async () => {
  process.env.TAVILY_API_KEY = "tvly-test";
  __setDeps({
    fetch: async (url) =>
      url === "https://api.tavily.com/search"
        ? response("upstream sad", { status: 503 })
        : response(RESULTS),
  });
  try {
    const out = await search({ query: "x", max_results: 2 });
    assert.match(out, /Example Title/);
  } finally {
    delete process.env.TAVILY_API_KEY;
  }
});

test("reports both failures when neither backend returns results", async () => {
  const seen = [];
  __setDeps({
    fetch: async (url) => {
      seen.push(new URL(url).origin);
      return response("<html>anomaly</html>", { status: 202 });
    },
  });
  const out = await search({ query: "x" });
  assert.match(out, /HTTP 202/);
  assert.match(out, /The backends may be/);
  assert.deepEqual(seen, ["https://html.duckduckgo.com", "https://www.bing.com"]);
});

test("falls back to Bing and decodes its redirect", async () => {
  const target = "https://example.org/bing-hit";
  const b64 = Buffer.from(target).toString("base64").replace(/\+/g, "-").replace(/\//g, "_");
  const bingHtml = [
    '<li class="b_algo"><h2><a href="https://www.bing.com/ck/a?x=1&amp;u=a1' + b64 + '">Bing <b>Title</b></a></h2>',
    '<p>A bing snippet</p></li>',
  ].join("");
  __setDeps({
    fetch: async (url) =>
      new URL(url).origin === "https://html.duckduckgo.com"
        ? response("", { status: 202 })
        : response(bingHtml),
  });
  const out = await search({ query: "x", max_results: 2 });
  assert.match(out, /1\. Bing Title/);
  assert.match(out, new RegExp(target.replace(/[.*+?^\${}()|[\]\\]/g, "\\$&")));
  assert.match(out, /A bing snippet/);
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
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"nope_tool","arguments":{}}}\n',
    'not json\n',
  ]);
  serve(fakeStdin, out);

  const init = await waitFor(1);
  assert.equal(init.result.protocolVersion, "2024-11-05");
  assert.equal((await waitFor(2)).error.code, -32601);
  assert.equal((await waitFor(3)).error.code, -32602);
  assert.equal((await waitFor(null)).error.code, -32700);
});

const EXTRACT_URL = "https://api.tavily.com/extract";

function extractBody(content) {
  return JSON.stringify({ results: [{ url: "https://example.com/a", raw_content: content }] });
}

test("read_page returns the extracted text through Tavily", async () => {
  process.env.TAVILY_API_KEY = "test-key";
  let seen;
  __setDeps({
    fetch: async (url, init) => {
      seen = { url, init };
      return response(extractBody("Hello page"));
    },
  });
  const text = await readPage({ url: "https://example.com/a" });
  assert.equal(seen.url, EXTRACT_URL);
  assert.equal(seen.init.headers.authorization, "Bearer test-key");
  assert.equal(seen.init.redirect, "error");
  assert.deepEqual(JSON.parse(seen.init.body), { urls: ["https://example.com/a"] });
  assert.match(text, /^https:\/\/example\.com\/a\n\nHello page$/);
});

test("read_page truncates long pages", async () => {
  process.env.TAVILY_API_KEY = "test-key";
  __setDeps({ fetch: async () => response(extractBody("x".repeat(25000))) });
  const text = await readPage({ url: "https://example.com/a" });
  assert.ok(text.endsWith("[truncated]"));
  assert.ok(text.length < 20200);
});

test("read_page refuses non-http and oversized URLs", async () => {
  __setDeps({ fetch: async () => assert.fail("must not fetch") });
  await assert.rejects(() => readPage({ url: "file:///etc/passwd" }), /http\(s\) URL/);
  await assert.rejects(() => readPage({ url: `https://x.test/${"a".repeat(3000)}` }), /http\(s\) URL/);
  await assert.rejects(() => readPage({ url: 42 }), /http\(s\) URL/);
});

test("read_page refuses credentials and non-public hosts before sending", async () => {
  process.env.TAVILY_API_KEY = "test-key";
  __setDeps({ fetch: async () => assert.fail("must not fetch") });
  await assert.rejects(() => readPage({ url: "https://user:pw@example.com/a" }), /credentials/);
  await assert.rejects(() => readPage({ url: "http://localhost:8080/a" }), /public host/);
  await assert.rejects(() => readPage({ url: "http://printer.local/a" }), /public host/);
  await assert.rejects(() => readPage({ url: "http://127.0.0.1/a" }), /public host/);
  await assert.rejects(() => readPage({ url: "https://intranet/a" }), /public host/);
  await assert.rejects(() => readPage({ url: "http://localhost./a" }), /public host/);
  await assert.rejects(() => readPage({ url: "http://printer.local./a" }), /public host/);
  await assert.rejects(() => readPage({ url: "http://printer.home.arpa/a" }), /public host/);
  await assert.rejects(() => readPage({ url: "http://home.arpa./a" }), /public host/);
});

test("read_page drops image lines without eating the prose after them", async () => {
  process.env.TAVILY_API_KEY = "test-key";
  const raw =
    "![badge](https://img.test/b.svg)\n\nReal paragraph.\n![broken](https://img.test/c.svg\nsecond line survives (including this note)";
  __setDeps({ fetch: async () => response(extractBody(raw)) });
  const text = await readPage({ url: "https://example.com/a" });
  assert.ok(!text.includes("b.svg"), "a standalone image line is dropped");
  assert.match(text, /Real paragraph\./);
  assert.match(
    text,
    /second line survives \(including this note\)/,
    "an incomplete image does not swallow the next line's closing parenthesis",
  );
});

test("read_page accepts a trailing-dot public host and normalizes it", async () => {
  process.env.TAVILY_API_KEY = "test-key";
  let body;
  __setDeps({
    fetch: async (_, init) => {
      body = JSON.parse(init.body);
      return response(extractBody("page"));
    },
  });
  await readPage({ url: "https://example.com./a" });
  assert.deepEqual(body.urls, ["https://example.com/a"]);
});

test("read_page strips the fragment from the submitted URL", async () => {
  process.env.TAVILY_API_KEY = "test-key";
  let body;
  __setDeps({
    fetch: async (_, init) => {
      body = JSON.parse(init.body);
      return response(extractBody("page"));
    },
  });
  await readPage({ url: "https://example.com/a?q=1#section" });
  assert.deepEqual(body.urls, ["https://example.com/a?q=1"]);
});

test("read_page explains a missing key instead of fetching", async () => {
  __setDeps({ fetch: async () => assert.fail("must not fetch") });
  await assert.rejects(() => readPage({ url: "https://example.com/a" }), /Tavily key/);
});

test("read_page reports the extract failure", async () => {
  process.env.TAVILY_API_KEY = "test-key";
  __setDeps({
    fetch: async () =>
      response(JSON.stringify({ results: [], failed_results: [{ url: "https://example.com/a", error: "404" }] })),
  });
  await assert.rejects(() => readPage({ url: "https://example.com/a" }), /tavily extract: 404/);
});
