import assert from "node:assert/strict";
import test from "node:test";

import {
  dateLine,
  injectDynamicSystem,
  rewriteOrigin,
  rewriteProps,
} from "./server.mjs";

const tools = [{ type: "function", function: { name: "websearch_search" } }];

test("injectDynamicSystem refreshes date and does not duplicate instructions", () => {
  const body = {
    messages: [
      {
        role: "system",
        content:
          "Today is 2026-07-26. The current time is approximately 19:00. Treat this as the current date and time for all references.\n\nCustom note",
      },
      { role: "user", content: "hi" },
    ],
    tools,
  };
  assert.equal(injectDynamicSystem(body, new Date(2026, 11, 24, 1, 30)), true);
  const first = body.messages[0].content;
  assert.ok(first.startsWith(dateLine(new Date(2026, 11, 24, 1, 30))));
  assert.ok(first.includes("Custom note"));
  assert.equal((first.match(/MUST call websearch_search/g) || []).length, 1);

  assert.equal(injectDynamicSystem(body, new Date(2026, 11, 24, 2, 45)), true);
  const second = body.messages[0].content;
  assert.ok(second.startsWith(dateLine(new Date(2026, 11, 24, 2, 45))));
  assert.equal((second.match(/MUST call websearch_search/g) || []).length, 1);
});

test("injectDynamicSystem leaves non-websearch requests untouched", () => {
  const body = {
    messages: [
      { role: "system", content: "Today is 2026-07-26. The current time is approximately 19:00. Treat this as the current date and time for all references." },
      { role: "user", content: "hi" },
    ],
  };
  assert.equal(injectDynamicSystem(body), false);
  assert.match(body.messages[0].content, /2026-07-26/);
});

test("injectDynamicSystem does not require search for read_page-only tools", () => {
  const body = {
    messages: [
      { role: "system", content: "Today is 2026-07-26. The current time is approximately 19:00. Treat this as the current date and time for all references." },
      { role: "user", content: "hi" },
    ],
    tools: [{ type: "function", function: { name: "websearch_read_page" } }],
  };
  assert.equal(injectDynamicSystem(body), false);
  assert.match(body.messages[0].content, /2026-07-26/);
});

test("rewriteProps preserves PLaMo and custom prompts, updates default", () => {
  const now = new Date(2026, 11, 24, 2, 45);
  const plamo = rewriteProps(
    { ui_settings: { systemMessage: "[plamo-translate]\ntarget_lang=ja" } },
    now,
  );
  assert.equal(plamo.ui_settings.systemMessage, "[plamo-translate]\ntarget_lang=ja");

  const custom = rewriteProps({ ui_settings: { systemMessage: "Custom persona" } }, now);
  assert.equal(custom.ui_settings.systemMessage, "Custom persona");

  const def = rewriteProps(
    {
      ui_settings: {
        systemMessage:
          "Today is 2026-07-26. The current time is approximately 19:00. Treat this as the current date and time for all references.\n\nAnswer stable.",
      },
    },
    now,
  );
  assert.ok(def.ui_settings.systemMessage.startsWith(dateLine(now)));
  assert.equal((def.ui_settings.systemMessage.match(/MUST call websearch_search/g) || []).length, 1);
});

test("rewriteOrigin only maps local proxy origins", () => {
  assert.equal(rewriteOrigin("http://127.0.0.1:18080"), "http://127.0.0.1:18081");
  assert.equal(rewriteOrigin("http://localhost:18080"), "http://127.0.0.1:18081");
  assert.equal(rewriteOrigin("https://evil.example"), "https://evil.example");
  assert.equal(rewriteOrigin(undefined), undefined);
});
