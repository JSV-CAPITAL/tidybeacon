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

function protectedReason(tab, host = address(tab), resume = false) {
  if (!host) return "Browser or local page";
  if (tab.discarded !== resume) return resume ? "Already open" : "Paused";
  if (tab.frozen || tab.mutedInfo?.reason === "capture") return "Protected";
  if (tab.active !== false) return "Active";
  if (tab.pinned !== false) return "Pinned";
  if (tab.audible !== false) return "Audio";
  if (tab.highlighted !== false) return "Highlighted";
  if (tab.pendingUrl || (tab.status !== "complete" && !(resume && tab.status === "unloaded"))) return "Loading";
  if (!tab.autoDiscardable) return "Protected";
  return "";
}

function regular(tab) {
  return tab?.incognito === false && Number.isInteger(tab.id) && tab.id >= 0 &&
    Number.isInteger(tab.windowId) && tab.windowId >= 0 && !!tab.url;
}

function keeperRank(tab) {
  if (!regular(tab) || !address(tab) || tab.pendingUrl || tab.status !== "complete" || tab.discarded !== false) return 0;
  return tab.active ? 4 : tab.pinned ? 3 : protectedReason(tab) ? 2 : 1;
}

function better(a, b) {
  return keeperRank(a) - keeperRank(b) || (a.lastAccessed || 0) - (b.lastAccessed || 0) || b.id - a.id;
}

export function tabRows(tabs, filter, search, now = Date.now(), hours = 24, group = "none", action = "pause") {
  const keepers = new Map();
  if (!Number.isInteger(hours) || hours < 1 || hours > 8760) return [];
  const copies = new Map();
  const windows = new Map();
  const query = search.trim().toLowerCase();
  const rows = [];
  for (const tab of tabs.filter(regular)) {
    if (!windows.has(tab.windowId)) windows.set(tab.windowId, windows.size + 1);
    const host = address(tab);
    const prior = keepers.get(tab.url);
    if (keeperRank(tab) && (!prior || better(tab, prior) > 0)) keepers.set(tab.url, tab);
    if (host) copies.set(tab.url, (copies.get(tab.url) || 0) + 1);
    const idle = tab.lastAccessed > 0 && Number.isFinite(tab.lastAccessed)
      ? Math.max(0, Math.floor((now - tab.lastAccessed) / hour)) : null;
    rows.push({ tab, host, idle, window: windows.get(tab.windowId), reason: protectedReason(tab, host, action === "resume") });
  }
  const matches = rows.filter(row => {
    row.copies = copies.get(row.tab.url) || 0;
    if (row.copies > 1) {
      row.keeper = keepers.get(row.tab.url);
      if (row.keeper === row.tab) {
        row.explanation = ["", "Most recent known use or first tab ID", "Protected", "Pinned", "Active"][keeperRank(row.tab)];
      }
    }
    if ((filter === "duplicates" || action === "close") && row.copies < 2) return false;
    if (action === "resume" && !row.tab.discarded) return false;
    if (action === "close" && !row.reason) {
      if (!row.keeper) row.reason = "No available keeper";
      else if (row.keeper === row.tab) row.reason = "Keep";
      else if (!hasTiming(row.tab) || !hasTiming(row.keeper)) row.reason = "Missing activity time";
    }
    if (filter === "inactive" && (row.idle === null || row.idle < hours || row.tab.active)) return false;
    return [row.tab.title, row.tab.url].some(value => value?.toLowerCase().includes(query));
  });
  if (filter === "duplicates") matches.sort((a, b) => a.tab.url.localeCompare(b.tab.url));
  if (filter === "inactive") matches.sort((a, b) => b.idle - a.idle);
  if (group === "site") matches.sort((a, b) => a.host.localeCompare(b.host));
  if (group === "window") matches.sort((a, b) => a.window - b.window);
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

function hasTiming(tab) {
  return Number.isFinite(tab.lastAccessed) && tab.lastAccessed > 0;
}

function unchanged(before, live) {
  return regular(before) && regular(live) && before.id === live.id && before.windowId === live.windowId &&
    before.url === live.url && before.title === live.title && before.lastAccessed === live.lastAccessed &&
    before.groupId === live.groupId && before.discarded === live.discarded && before.active === live.active &&
    before.pinned === live.pinned && before.audible === live.audible && before.highlighted === live.highlighted &&
    before.autoDiscardable === live.autoDiscardable && !live.pendingUrl && before.status === live.status;
}

export async function resumeTabs(api, selection) {
  let count = 0;
  const seen = new Set();
  for (const tab of selection) {
    if (!regular(tab) || seen.has(tab.id) || protectedReason(tab, address(tab), true)) continue;
    seen.add(tab.id);
    try {
      const live = await api.get(tab.id);
      if (!unchanged(tab, live) || protectedReason(live, address(live), true)) continue;
      await api.reload(tab.id);
      const after = await current(api, tab);
      if (after?.discarded === false) count++;
    } catch { /* A rejected or unconfirmed reload is never retried. */ }
  }
  return count;
}

export async function closeDuplicates(api, reviewed, confirmed = false) {
  if (confirmed !== true) return 0;
  const targets = new Set(reviewed.map(row => row.tab.id));
  if (targets.size !== reviewed.length || reviewed.some(row => !row.keeper || targets.has(row.keeper.id))) return 0;
  let count = 0;
  for (const {tab, keeper, reason} of reviewed) {
    if (reason || !regular(tab) || !regular(keeper) || tab.url !== keeper.url ||
        protectedReason(tab) || !hasTiming(tab) || !hasTiming(keeper) || !keeperRank(keeper)) continue;
    try {
      // Check both reviewed identities in one snapshot immediately before each individual close.
      const all = await api.query({});
      const candidate = all.find(t => t.id === tab.id);
      const kept = all.find(t => t.id === keeper.id);
      if (!unchanged(tab, candidate) || !unchanged(keeper, kept) || protectedReason(candidate) ||
          !keeperRank(kept) || all.some(t => t.url === tab.url && keeperRank(t) && better(t, kept) > 0)) continue;
      await api.remove(tab.id);
      const after = await api.query({});
      if (!after.some(t => t.id === tab.id) && after.some(t => unchanged(keeper, t))) count++;
    } catch { /* Closed, replaced or policy-blocked. Never replay. */ }
  }
  return count;
}
