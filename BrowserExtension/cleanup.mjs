export const categories = new Map([
  ["cache", "Cached images and files"],
  ["cookies", "Cookies"],
  ["history", "Browsing history"],
  ["downloads", "Download history"]
]);

export const ranges = new Map([
  ["1", "Last hour"],
  ["24", "Last 24 hours"],
  ["168", "Last 7 days"],
  ["672", "Last 4 weeks"],
  ["all", "All time"]
]);

function origin(line) {
  const invalid = new Error("Enter one exact site per line, like https://www.example.com. Omit paths and wildcards.");
  const value = line.toLowerCase().replace(/\/$/, "");
  if (!/^https?:\/\/[a-z0-9.-]+(:[0-9]+)?$/.test(value)) throw invalid;
  let url;
  try {
    url = new URL(value);
  } catch {
    throw invalid;
  }
  const labels = url.hostname.split(".");
  if (url.origin !== value || url.hostname.length > 253 || labels.length < 2 ||
      !/^[a-z]/.test(labels.at(-1)) ||
      labels.some(part => !/^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/.test(part))) throw invalid;
  return url.origin;
}

export function review(keys, hours, sites, now = Date.now()) {
  if (!keys.length || keys.some(key => !categories.has(key))) throw new Error("Choose the data to clear.");
  if (!ranges.has(hours)) throw new Error("Choose a time range.");
  const types = Object.fromEntries(keys.map(key => [key, true]));
  const options = { since: hours === "all" ? 0 : now - Number(hours) * 3600000 };
  const summary = [ranges.get(hours), ...keys.map(key => categories.get(key))];
  if (sites.trim()) {
    if (types.history || types.downloads) {
      throw new Error("History covers every site. Deselect both history options or remove the exclusions.");
    }
    const entries = sites.split("\n").map(line => line.trim()).filter(Boolean);
    options.excludeOrigins = [...new Set(entries.map(origin))];
    summary.push("", "Keep data for", ...options.excludeOrigins);
    if (types.cache) summary.push("Cache exclusions match the exact scheme, host and port.");
    if (types.cookies) summary.push("Cookie exclusions cover the whole registered domain.");
  } else {
    summary.push("", "Across all sites in this profile");
  }
  if (types.cookies) summary.push("Clearing cookies can sign you out.");
  if (types.history) summary.push("Deleting synced history may erase it on other devices and your account.");
  if (types.downloads) summary.push("Downloaded files stay on disk.");

  let submitted = false;
  return {
    summary: summary.join("\n"),
    async confirm(api) {
      if (submitted) throw new Error("Already submitted.");
      submitted = true;
      const completion = api.remove(options, types);
      if (!completion?.then) throw new Error("Missing browser confirmation.");
      await completion;
    }
  };
}
