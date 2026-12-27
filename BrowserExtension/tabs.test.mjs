import assert from "node:assert/strict";
import test from "node:test";
import { tabRows, showTab, pauseTabs } from "./tabs.mjs";

const now = 1_800_000_000_000;
const yesterday = now - 24 * 3_600_000;

function tab(id, overrides = {}) {
  return {
    id, windowId: 7, incognito: false, title: "Project", url: "https://example.test/plan",
    active: false, pinned: false, highlighted: false, audible: false, discarded: false,
    autoDiscardable: true, status: "complete", lastAccessed: yesterday, ...overrides
  };
}

test("duplicates use exact web URLs across regular windows and search keeps the true copy count", () => {
  const tabs = [
    tab(1), tab(2, { title: "Notes", windowId: 8 }), tab(3, { url: "https://example.test/plan#1" }),
    tab(4, { url: "https://example.test/plan?q=2" }), tab(5, { incognito: true }),
    tab(6, { url: "chrome://newtab/" }), tab(7, { url: "chrome://newtab/" }), tab(8, { url: undefined })
  ];
  const rows = tabRows(tabs, "duplicates", "", now);
  assert.deepEqual(rows.map(row => [row.tab.id, row.window, row.copies]), [[1, 1, 2], [2, 2, 2]]);
  assert.deepEqual(tabRows(tabs, "duplicates", " NOTE ", now).map(r => [r.tab.id, r.copies]), [[2, 2]]);
  assert.deepEqual(tabRows(tabs, "all", "EXAMPLE.TEST", now).map(r => r.tab.id), [1, 2, 3, 4]);
  assert.equal(tabRows(tabs, "all", "missing", now).length, 0);
});

test("inactive filter needs actual activity timestamps and skips active tabs", () => {
  const tabs = [
    tab(1), tab(2, { lastAccessed: yesterday + 1 }), tab(3, { lastAccessed: undefined }),
    tab(4, { active: true }), tab(5, { lastAccessed: 0 }), tab(6, { lastAccessed: yesterday - 7_200_000 }),
    tab(7, { lastAccessed: now + 1 })
  ];
  assert.deepEqual(tabRows(tabs, "inactive", "", now).map(row => [row.tab.id, row.idle]), [[6, 26], [1, 24]]);
});

test("a pause never targets active, pinned, audio, private, browser, protected or loading tabs", async () => {
  const protectedTabs = [
    { active: true }, { pinned: true }, { audible: true }, { highlighted: true }, { discarded: true },
    { incognito: true }, { autoDiscardable: false }, { pendingUrl: "https://example.test" },
    { status: "loading" }, { url: "chrome://settings" }, { url: "file:///private" }, { url: undefined },
    { audible: undefined }, { id: undefined }, { id: -1 }
  ].map((fields, i) => tab(i, fields));
  assert.ok(tabRows(protectedTabs, "all", "", now).every(r => r.reason));
  const discarded = [];
  const api = {
    get: async id => protectedTabs[id],
    discard: async id => { discarded.push(id); return tab(id, { discarded: true }); }
  };
  assert.equal(await pauseTabs(api, protectedTabs), 0);
  assert.equal(await pauseTabs(api, protectedTabs.map((_, i) => tab(i))), 0);
  assert.deepEqual(discarded, []);
});

test("recheck the reviewed page, title, activity and window before every discard", async () => {
  const changes = [
    { id: 31 }, { url: "https://other.test/" }, { windowId: 6 }, { title: "New draft" }, { lastAccessed: now },
    { active: true }, { pinned: true }, { audible: true }, { url: undefined }, {}
  ];
  const calls = [];
  const paused = await pauseTabs({
    get: async id => tab(id, changes[id]),
    discard: async id => { calls.push(id); return tab(id, { discarded: true }); }
  }, [...changes.map((_, i) => tab(i)), tab(9)]);
  assert.equal(paused, 1);
  assert.deepEqual(calls, [9]);
});

test("only confirmed discards count, even with closed tabs and partial failures", async () => {
  const calls = [];
  const paused = await pauseTabs({
    get: async id => {
      if (id === 0) throw new Error("Closed");
      return tab(id);
    },
    discard: async id => {
      calls.push(id);
      if (id === 1) throw new Error("Policy");
      if (id === 2) return;
      if (id === 3) return { id, discarded: false };
      if (id === 4) return tab(10, { discarded: true });
      return tab(id, { discarded: true });
    }
  }, Array.from({ length: 6 }, (_, i) => tab(i)));
  assert.equal(paused, 1);
  assert.deepEqual(calls, [1, 2, 3, 4, 5]);
});

test("show focuses the reviewed tab and its window, refusing a replaced page", async () => {
  const calls = [];
  const api = {
    tabs: { get: async id => tab(id), update: async (...params) => calls.push(params) },
    windows: { update: async (...params) => calls.push(params) }
  };
  await assert.rejects(() => showTab(api, tab(11, { url: "https://other.test/" })), /changed/);
  await showTab(api, tab(11));
  assert.deepEqual(calls, [[11, { active: true }], [7, { focused: true }]]);
});

test("a replacement needs Chrome's old-to-new ID event and matching URL and window", async () => {
  const listeners = new Set();
  const emit = (added, removed) => { for (const listener of listeners) listener(added, removed); };
  const api = {
    onReplaced: {
      addListener: listener => listeners.add(listener),
      removeListener: listener => listeners.delete(listener)
    },
    get: async id => tab(id),
    discard: async id => {
      emit(100, 50);
      if (id === 5) setTimeout(() => emit(id + 10, id), 0);
      else emit(id + 10, id);
      if (id === 1) return tab(100, { discarded: true });
      if (id === 2) return tab(12, { discarded: true, url: "https://other.test/" });
      if (id === 3) return tab(13, { discarded: true, windowId: 19 });
      if (id === 4) throw new Error("Policy");
      return tab(id + 10, { discarded: true });
    }
  };
  for (const id of [1, 2, 3, 4, 5, 6]) {
    assert.equal(await pauseTabs(api, [tab(id)]), id >= 5 ? 1 : 0);
    assert.equal(listeners.size, 0);
  }
});
