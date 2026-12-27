import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { review } from "./cleanup.mjs";

test("the extension runs only on demand with a single required permission", () => {
  const manifest = JSON.parse(readFileSync(new URL("./manifest.json", import.meta.url)));
  assert.deepEqual(manifest.permissions, ["browsingData"]);
  assert.deepEqual(manifest.optional_permissions, ["tabs"]);
  assert.equal(manifest.incognito, "not_allowed");
  for (const key of ["host_permissions", "optional_host_permissions",
                     "background", "content_scripts", "externally_connectable"]) {
    assert.equal(key in manifest, false);
  }
});

test("review freezes the scope until one explicit confirmation", async () => {
  const calls = [];
  const api = { remove: async (...args) => { calls.push(args); } };
  const keys = ["cookies", "cache"];
  const request = review(keys, "24", "https://EXAMPLE.com/\nhttps://example.com\nhttp://demo.test:8080", 1e9);
  keys.push("history");
  assert.match(request.summary, /sign you out/);
  assert.match(request.summary, /https:\/\/example.com/);
  assert.equal(calls.length, 0);
  await request.confirm(api);
  await assert.rejects(() => request.confirm(api), /Already submitted/);
  assert.deepEqual(calls, [[
    { since: 913600000, excludeOrigins: ["https://example.com", "http://demo.test:8080"] },
    { cookies: true, cache: true }
  ]]);
});

test("only supported selections and time ranges reach Chrome", async () => {
  for (const keys of [[], ["passwords"], ["history", "formData"], ["__proto__"]]) {
    assert.throws(() => review(keys, "all", ""));
  }
  for (const range of ["", "-1", "0", "Infinity", "yesterday"]) {
    assert.throws(() => review(["history"], range, ""));
  }
  for (const range of ["1", "168", "672", "all"]) {
    const request = review(["history", "downloads"], range, "", 1e10);
    assert.match(request.summary, /other devices/);
    assert.match(request.summary, /Downloaded files stay/);
    let actual;
    await request.confirm({ remove: async (...args) => { actual = args; } });
    const since = range === "all" ? 0 : 1e10 - Number(range) * 3600000;
    assert.deepEqual(actual, [{ since }, { history: true, downloads: true }]);
  }
});

test("invalid or unsupported exclusions never silently fall back to all sites", () => {
  for (const history of ["history", "downloads"]) {
    assert.throws(() => review(["cache", history], "1", "https://example.com"), /every site/);
  }
  for (const site of ["*", "example.com", "https://*.example.com", "file:///tmp", "https://host",
                      "https://a..b", "https://x.y:65536", "https://a.b/?", "https://a.b/path",
                      "https://a.b#x", "https://user@a.b", "https://a.b/..", "https://a.b,https://c.d"]) {
    assert.throws(() => review(["cookies"], "24", "https://good.example\n" + site));
  }
});

test("rejections and missing completion fail without retrying", async () => {
  for (const remove of [() => undefined, async () => { throw new Error("policy"); }]) {
    const request = review(["cache"], "1", "");
    await assert.rejects(() => request.confirm({ remove }));
    await assert.rejects(() => request.confirm({ remove }), /Already submitted/);
  }
});
