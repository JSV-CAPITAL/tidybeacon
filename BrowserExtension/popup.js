import { categories, ranges, review } from "./cleanup.mjs";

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
  confirm.hidden = false;
  byId("heading").focus();
};

byId("back").onclick = () => {
  pending = undefined;
  confirm.hidden = true;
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
  }
};
