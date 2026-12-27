const hour = 3_600_000;

function address(tab) {
  try {
    const url = new URL(tab.url);
    if (["http:", "https:"].includes(url.protocol)) return url.host;
  } catch {
    // Chrome omits the URL if access is revoked.
  }
  return "";
}

function protectedReason(tab, host = address(tab)) {
  if (!host) return "Browser or local page";
  if (tab.discarded) return "Paused";
  if (tab.active !== false) return "Active";
  if (tab.pinned !== false) return "Pinned";
  if (tab.audible !== false) return "Audio";
  if (tab.highlighted !== false) return "Highlighted";
  if (tab.status !== "complete" || tab.pendingUrl) return "Loading";
  if (!tab.autoDiscardable) return "Protected";
  return "";
}

function regular(tab) {
  return tab?.incognito === false && Number.isInteger(tab.id) && tab.id >= 0 &&
    Number.isInteger(tab.windowId) && tab.windowId >= 0 && !!tab.url;
}

export function tabRows(tabs, filter, search, now = Date.now()) {
  const copies = new Map();
  const windows = new Map();
  const query = search.trim().toLowerCase();
  const rows = [];
  for (const tab of tabs.filter(regular)) {
    if (!windows.has(tab.windowId)) windows.set(tab.windowId, windows.size + 1);
    const host = address(tab);
    if (host) copies.set(tab.url, (copies.get(tab.url) || 0) + 1);
    const idle = tab.lastAccessed > 0 && Number.isFinite(tab.lastAccessed)
      ? Math.max(0, Math.floor((now - tab.lastAccessed) / hour)) : null;
    rows.push({ tab, host, idle, window: windows.get(tab.windowId), reason: protectedReason(tab, host) });
  }
  const matches = rows.filter(row => {
    row.copies = copies.get(row.tab.url) || 0;
    if (filter === "duplicates" && row.copies < 2) return false;
    if (filter === "inactive" && (row.idle === null || row.idle < 24 || row.tab.active)) return false;
    return [row.tab.title, row.tab.url].some(value => value?.toLowerCase().includes(query));
  });
  if (filter === "duplicates") matches.sort((a, b) => a.tab.url.localeCompare(b.tab.url));
  if (filter === "inactive") matches.sort((a, b) => b.idle - a.idle);
  return matches;
}

async function current(tabs, tab) {
  if (!regular(tab)) return;
  const live = await tabs.get(tab.id);
  if (regular(live) && live.id === tab.id && live.windowId === tab.windowId &&
      live.url === tab.url && !live.pendingUrl) return live;
}

export async function showTab(chrome, tab) {
  if (!await current(chrome.tabs, tab)) throw new Error("Tab changed.");
  await chrome.tabs.update(tab.id, { active: true });
  await chrome.windows.update(tab.windowId, { focused: true });
}

async function discard(tabs, tab) {
  // Chrome can give the paused tab a new ID. A duplicate URL alone cannot prove identity.
  let listener, timeout;
  const replacement = new Promise(resolve => {
    listener = (added, removed) => { if (removed === tab.id) resolve(added); };
  });
  tabs.onReplaced?.addListener(listener);
  try {
    // Always pass a specific ID. Without one Chrome chooses a different tab.
    const result = await tabs.discard(tab.id);
    if (!regular(result) || result.windowId !== tab.windowId || result.url !== tab.url ||
        result.pendingUrl || result.discarded !== true) return false;
    if (result.id === tab.id) return true;
    if (!tabs.onReplaced) return false;
    const added = await Promise.race([replacement, new Promise(resolve => { timeout = setTimeout(resolve, 500); })]);
    return result.id === added;
  } finally {
    clearTimeout(timeout);
    tabs.onReplaced?.removeListener(listener);
  }
}

export async function pauseTabs(tabs, selection) {
  let paused = 0;
  const seen = new Set();
  for (const tab of selection) {
    if (!regular(tab) || seen.has(tab.id) || protectedReason(tab)) continue;
    seen.add(tab.id);
    try {
      const live = await current(tabs, tab);
      if (!live || protectedReason(live) || live.lastAccessed !== tab.lastAccessed ||
          live.title !== tab.title) continue;
      if (await discard(tabs, tab)) paused++;
    } catch {
      // Closed tabs and policy failures leave the rest of the selection independent.
    }
  }
  return paused;
}
