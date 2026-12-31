import { categories, ranges, review } from "./cleanup.mjs";
import { tabRows, showTab, pauseTabs, resumeTabs, closeDuplicates } from "./tabs.mjs";

const byId = id => document.getElementById(id);
const choices = byId("choices");
const confirm = byId("confirmation");
const clear = byId("clear");
const ack = byId("ack");
const error = byId("error");
const status = byId("status");
let pending;

for (const [key, name] of categories) {
  const label = document.createElement("label");
  const box = document.createElement("input");
  box.type = "checkbox";
  box.name = "category";
  box.value = key;
  label.append(box, name);
  byId("categories").append(label);
}
for (const [hours, name] of ranges) byId("range").add(new Option(name, hours));

if (typeof globalThis.chrome?.browsingData?.remove === "function") {
  byId("review").disabled = false;
} else {
  error.textContent = "Browsing data controls are unavailable. Use the browser’s privacy settings.";
}

choices.onsubmit = event => {
  event.preventDefault();
  if (choices.hidden || byId("review").disabled) return;
  error.textContent = status.textContent = "";
  try {
    pending = review(new FormData(choices).getAll("category"), byId("range").value, byId("sites").value);
  } catch (problem) {
    error.textContent = problem.message;
    return;
  }
  byId("summary").textContent = pending.summary;
  choices.hidden = true;
  ack.checked = false;
  clear.disabled = true;
  byId("browser").disabled = true;
  confirm.hidden = false;
  byId("heading").focus();
};

byId("back").onclick = () => {
  pending = undefined;
  confirm.hidden = true;
  byId("browser").disabled = false;
  choices.hidden = false;
  byId("review").focus();
};
ack.onchange = () => { clear.disabled = !ack.checked; };
clear.onclick = async () => {
  if (!pending || !ack.checked) return;
  const request = pending;
  pending = undefined;
  confirm.hidden = true;
  status.textContent = "Clearing data… Keep this popup open for the result.";
  try {
    await request.confirm(chrome.browsingData);
    status.textContent = "The browser finished the request. It doesn’t report how many items were cleared.";
  } catch {
    status.textContent = "";
    error.textContent = "Couldn’t confirm cleanup. Some data may already be gone. Check your browser settings.";
  } finally {
    byId("browser").disabled = false;
  }
};

const tabAccess = { permissions: ["tabs"] };
const tabStatus = byId("tabStatus");
const tabList = byId("tabList");
const tabTools = byId("tabTools");
const filter = byId("filter");
const search = byId("search");
const saved = byId("saved");
const pause = byId("pause");
const selected = new Set();
const action = byId("tabAction");
const group = byId("tabGroup");
const hours = byId("idleHours");
let closing = [];
let displayed = [];

function cancelClosing() {
  closing = [];
  byId("closeRows").replaceChildren();
  byId("closeReview").hidden = true;
  tabList.hidden = byId("warning").hidden = pause.hidden = false;
}
let tabs = [];

function busy(active) {
  for (const key of ["privacy", "browser", "allow", "refresh", "revoke", "tabTools"]) {
    byId(key).disabled = active;
  }
}

function resetTabs() {
  cancelClosing();
  displayed = [];
  byId("tabHealth").textContent = "";
  byId("tabCount").textContent = "";
  tabs = [];
  selected.clear();
  tabList.replaceChildren();
  tabStatus.textContent = "";
  tabTools.hidden = byId("permission").hidden = byId("controls").hidden = true;
}

function switchPane(care) {
  resetTabs();
  filter.value = "all";
  action.value = "pause";
  search.value = "";
  byId("cleanup").hidden = care;
  byId("care").hidden = !care;
  byId("privacy").setAttribute("aria-pressed", String(!care));
  byId("browser").setAttribute("aria-pressed", String(care));
  if (care) loadTabs();
}

function selectionChanged() {
  cancelClosing();
  saved.checked = false;
  saved.disabled = !selected.size;
  pause.disabled = true;
  const verb = {pause: "Pause", resume: "Resume", close: "Review closing"}[action.value];
  pause.textContent = verb + " " + (selected.size || "selected") + (selected.size === 1 ? " tab" : " tabs");
  byId("tabWarning").textContent = {
    pause: "I’ve saved my work. Paused tabs reload on return.",
    resume: "Reload selected paused pages. This may use data.",
    close: "I’ve saved my work and will review the copies to keep."
  }[action.value];
}

function renderTabs() {
  tabList.replaceChildren();
  selected.clear();
  selectionChanged();
  byId("idleLabel").hidden = filter.value !== "inactive";
  const threshold = filter.value === "inactive" ? hours.valueAsNumber : 24;
  const rows = tabRows(tabs, filter.value, search.value, Date.now(), threshold, group.value, action.value);
  displayed = rows;
  const regular = tabs.filter(t => t.incognito === false);
  byId("tabHealth").textContent = regular.length + " tabs · " + regular.filter(t => t.discarded).length +
    " paused · Per-tab CPU and memory unavailable";
  if (!Number.isInteger(threshold) || threshold < 1 || threshold > 8760) {
    byId("tabCount").textContent = "Choose 1–8,760 whole hours.";
    return;
  }
  const noTiming = tabs.length && !tabs.some(tab => tab.lastAccessed > 0);
  byId("tabCount").textContent = filter.value === "inactive" && noTiming
    ? "Tab activity requires Chrome 121 or newer."
    : !rows.length ? "No matching tabs." : `${rows.length} tab${rows.length === 1 ? "" : "s"} · ${rows.filter(row => !row.reason).length} eligible`;
  let lastGroup;
  for (const row of rows) {
    const key = group.value === "site" ? row.host || "Other" : group.value === "window" ? "Window " + row.window : "";
    if (key && lastGroup !== key) {
      const heading = document.createElement("li");
      heading.textContent = key;
      heading.className = "tabGroup";
      tabList.append(heading);
      lastGroup = key;
    }
    const { tab, host, idle, copies, reason } = row;
    const item = document.createElement("li");
    const label = document.createElement("label");
    const box = document.createElement("input");
    box.type = "checkbox";
    box.disabled = !!reason;
    box.onchange = () => {
      if (box.checked) selected.add(tab);
      else selected.delete(tab);
      selectionChanged();
    };
    const text = document.createElement("span");
    const name = document.createElement("bdi");
    name.textContent = tab.title || host || "Untitled";
    const details = document.createElement("small");
    details.textContent = [host, `Window ${row.window} · Tab ${tab.index + 1}`].filter(Boolean).join(" · ");
    const info = document.createElement("small");
    info.textContent = [reason, row.explanation && ("Keeper · " + row.explanation), copies > 1 && `${copies} copies`, !tab.active && idle >= 1 && `${idle}h idle`]
      .filter(Boolean).join(" · ");
    text.append(name, details, info);
    text.title = tab.url;
    label.append(box, text);
    const show = document.createElement("button");
    show.textContent = "Show";
    show.setAttribute("aria-label", `Show tab ${name.textContent}`);
    show.onclick = async () => {
      busy(true);
      try {
        await showTab(chrome, tab);
        window.close();
      } catch {
        tabStatus.textContent = "Couldn’t show this tab. Refresh and try again.";
      } finally {
        busy(false);
      }
    };
    item.append(label, show);
    tabList.append(item);
  }
}

async function loadTabs(message = "") {
  resetTabs();
  busy(true);
  tabStatus.textContent = "Checking tab access…";
  try {
    if (!await chrome.permissions.contains(tabAccess)) {
      byId("permission").hidden = false;
      tabStatus.textContent = message;
      return;
    }
    byId("controls").hidden = false;
    tabs = await chrome.tabs.query({});
    tabTools.hidden = false;
    renderTabs();
    tabStatus.textContent = message;
  } catch {
    tabStatus.textContent = (message + " Couldn’t read tabs. Reopen Browser Care or check Chrome permissions.").trim();
  } finally {
    busy(false);
  }
}

byId("privacy").onclick = () => switchPane(false);
byId("browser").onclick = () => switchPane(true);
byId("refresh").onclick = () => loadTabs();
filter.onchange = group.onchange = action.onchange = hours.oninput = search.oninput = renderTabs;
saved.onchange = () => { pause.disabled = !saved.checked || !selected.size; };

for (const [id, method] of [["allow", "request"], ["revoke", "remove"]]) {
  byId(id).onclick = async () => {
    busy(true);
    let message = "Tab access unchanged.";
    try {
      if (await chrome.permissions[method](tabAccess)) {
        message = id === "allow" ? "" : "Tab access removed.";
      }
    } catch {
      message = "Couldn’t change access. Check Chrome permissions.";
    }
    await loadTabs(message);
  };
}

async function performTabs(operation, requested) {
  busy(true);
  cancelClosing();
  tabStatus.textContent = "Keep the popup open until the action finishes.";
  const fn = {pause: pauseTabs, resume: resumeTabs, close: closeDuplicates}[operation];
  const count = await fn(chrome.tabs, requested, operation === "close");
  const verb = {pause: "Paused", resume: "Resumed", close: "Closed"}[operation];
  await loadTabs(verb + " " + count + " of " + requested.length + "." +
    (count === requested.length ? "" : " Others changed, were protected or couldn’t be confirmed."));
}

pause.onclick = async () => {
  if (!saved.checked || !selected.size || pause.disabled) return;
  if (action.value !== "close") return performTabs(action.value, [...selected]);
  closing = displayed.filter(row => selected.has(row.tab) && !row.reason && row.keeper);
  if (closing.length !== selected.size) return renderTabs();
  const list = byId("closeRows");
  list.replaceChildren();
  const windows = new Map(tabRows(tabs, "all", "").map(r => [r.tab.id, r.window]));
  for (const {tab, keeper} of closing) {
    const item = document.createElement("li");
    const describe = t => (t.title || "Untitled") + " · Window " + windows.get(t.id) + " · Tab " + (t.index + 1);
    item.textContent = "Close " + describe(tab) + "\nKeep " + describe(keeper) + "\n" + tab.url;
    list.append(item);
  }
  tabList.hidden = byId("warning").hidden = pause.hidden = true;
  byId("closeReview").hidden = false;
  byId("closeConfirmed").textContent = "Close " + closing.length + " duplicates";
  byId("backTabs").focus();
};
byId("backTabs").onclick = selectionChanged;
byId("closeConfirmed").onclick = async () => {
  if (!saved.checked || !closing.length || action.value !== "close" || byId("closeReview").hidden) return;
  await performTabs("close", closing);
};
