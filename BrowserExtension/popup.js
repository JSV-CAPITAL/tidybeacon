import { categories, ranges, review } from "./cleanup.mjs";
import { tabRows, showTab, pauseTabs } from "./tabs.mjs";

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
let tabs = [];

function busy(active) {
  for (const key of ["privacy", "browser", "allow", "refresh", "revoke", "tabTools"]) {
    byId(key).disabled = active;
  }
}

function resetTabs() {
  tabs = [];
  selected.clear();
  tabList.replaceChildren();
  tabStatus.textContent = "";
  tabTools.hidden = byId("permission").hidden = byId("controls").hidden = true;
}

function switchPane(care) {
  resetTabs();
  filter.value = "all";
  search.value = "";
  byId("cleanup").hidden = care;
  byId("care").hidden = !care;
  byId("privacy").setAttribute("aria-pressed", String(!care));
  byId("browser").setAttribute("aria-pressed", String(care));
  if (care) loadTabs();
}

function selectionChanged() {
  saved.checked = false;
  saved.disabled = !selected.size;
  pause.disabled = true;
  pause.textContent = selected.size
    ? `Pause ${selected.size} tab${selected.size === 1 ? "" : "s"}` : "Pause selected tabs";
}

function renderTabs() {
  tabList.replaceChildren();
  selected.clear();
  selectionChanged();
  const rows = tabRows(tabs, filter.value, search.value);
  const noTiming = tabs.length && !tabs.some(tab => tab.lastAccessed > 0);
  byId("tabCount").textContent = filter.value === "inactive" && noTiming
    ? "Tab activity requires Chrome 121 or newer."
    : !rows.length ? "No matching tabs." : `${rows.length} tab${rows.length === 1 ? "" : "s"} · ${rows.filter(row => !row.reason).length} eligible to pause`;
  for (const row of rows) {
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
    info.textContent = [reason, copies > 1 && `${copies} copies`, !tab.active && idle >= 1 && `${idle}h idle`]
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
filter.onchange = search.oninput = renderTabs;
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

pause.onclick = async () => {
  if (!saved.checked || !selected.size || pause.disabled) return;
  const selection = [...selected];
  busy(true);
  tabStatus.textContent = "Pausing tabs… Keep this popup open for the result.";
  const count = await pauseTabs(chrome.tabs, selection);
  const outcome = count === selection.length ? "" : " Others changed, were protected or couldn’t be confirmed.";
  await loadTabs(`Paused ${count} of ${selection.length}.${outcome}`);
};
