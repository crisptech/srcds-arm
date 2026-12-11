"use strict";

// The token arrives once in the URL fragment (#token=...&outside=ok), which browsers never send
// to the server. We keep it for this tab only and remove it from the address bar.
const TABS = ["overview", "players", "health", "console", "settings"];
const tabFromHash = () => (TABS.includes(location.hash.slice(1)) ? location.hash.slice(1) : "overview");
const START_TAB = tabFromHash();
const params = new URLSearchParams(location.hash.slice(1));
let TOKEN = params.get("token") || "";
let OUTSIDE = params.get("outside") || "";
try {
  if (TOKEN) { sessionStorage.setItem("token", TOKEN); sessionStorage.setItem("outside", OUTSIDE); }
  else { TOKEN = sessionStorage.getItem("token") || ""; OUTSIDE = sessionStorage.getItem("outside") || ""; }
} catch (e) { /* storage blocked: the token still works until the tab closes */ }
// Keep only the page name in the address bar (#players), so refresh and Back work.
if (location.hash) history.replaceState(null, "", START_TAB === "overview" ? location.pathname : `#${START_TAB}`);

const $ = (id) => document.getElementById(id);
let NAME = "";
let lastOverview = null;
let logTimer = null;

function el(tag, attrs = {}, ...children) {
  const e = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (k === "class") e.className = v;
    else if (k.startsWith("on")) e.addEventListener(k.slice(2), v);
    else e.setAttribute(k, v);
  }
  for (const c of children) if (c !== null && c !== undefined) e.append(c);
  return e;
}

function toast(msg, isError = false) {
  const t = $("toast");
  t.textContent = msg;
  t.className = "toast" + (isError ? " error" : "");
  t.hidden = false;
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => { t.hidden = true; }, isError ? 7000 : 3500);
}

function signedOut() {
  $("signin").hidden = false;
  document.querySelector(".tabs").hidden = true;
  document.querySelectorAll(".tab").forEach((s) => { s.hidden = true; });
  $("srv-sub").textContent = "Not signed in";
  $("state-pill").hidden = true;
}

// Errors stay next to the control that failed (in its card) until the next try.
function showError(anchor, msg) {
  const card = anchor && anchor.closest(".card");
  if (!card) { toast(msg, true); return; }
  let p = card.querySelector(":scope > .err");
  if (!p) { p = el("p", { class: "err", role: "alert" }); card.append(p); }
  p.textContent = msg;
  p.hidden = false;
}
function clearError(anchor) {
  const p = anchor && anchor.closest(".card") && anchor.closest(".card").querySelector(":scope > .err");
  if (p) p.hidden = true;
}

async function api(path, body) {
  const opts = { headers: { "X-Panel-Token": TOKEN } };
  if (body !== undefined) {
    opts.method = "POST";
    opts.headers["Content-Type"] = "application/json";
    opts.body = JSON.stringify(body);
  }
  const res = await fetch(path, opts);
  if (res.status === 401) { signedOut(); throw new Error("Not signed in"); }
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `Request failed (${res.status})`);
  return data;
}

async function act(action, extra = {}, button, anchor = button) {
  if (button) button.disabled = true;
  clearError(anchor);
  try {
    const r = await api("/api/action", { name: NAME, action, ...extra });
    if (r.message) toast(r.message);
    return r;
  } catch (e) {
    showError(anchor, e.message);
    throw e;
  } finally {
    if (button) button.disabled = false;
  }
}

// ---------------------------------------------------------------- tabs
function showTab(name) {
  document.querySelectorAll(".tabs button").forEach((b) => {
    const on = b.dataset.tab === name;
    b.setAttribute("aria-selected", String(on));
    b.tabIndex = on ? 0 : -1;
  });
  document.querySelectorAll(".tab").forEach((s) => { s.hidden = s.id !== `tab-${name}`; });
  clearInterval(logTimer);
  if (name === "console") { loadLogs(); logTimer = setInterval(() => { if ($("log-follow").checked) loadLogs(); }, 5000); }
  if (name === "health" && !$("diag-groups").childElementCount) runDiagnostics();
  if (name === "settings") loadConfig();
  if (name === "players" && lastOverview) renderPlayers(lastOverview.players);
}
function openTab(name) {
  if (tabFromHash() !== name) history.pushState(null, "", name === "overview" ? location.pathname : `#${name}`);
  showTab(name);
}
document.querySelectorAll(".tabs button").forEach((b) => b.addEventListener("click", () => openTab(b.dataset.tab)));
window.addEventListener("popstate", () => showTab(tabFromHash()));
// Arrow keys move between tabs, as in any tab bar.
document.querySelector(".tabs").addEventListener("keydown", (e) => {
  const i = TABS.indexOf(document.activeElement.dataset.tab);
  if (i < 0) return;
  const j = { ArrowRight: i + 1, ArrowLeft: i - 1, Home: 0, End: TABS.length - 1 }[e.key];
  if (j === undefined) return;
  e.preventDefault();
  const next = TABS[(j + TABS.length) % TABS.length];
  openTab(next);
  document.querySelector(`[data-tab="${next}"]`).focus();
});

// ---------------------------------------------------------------- overview
function fmtSince(since) {
  if (!since) return "";
  const d = new Date(since.replace(/^\w{3} /, "").replace(" ", "T"));
  if (isNaN(d)) return `since ${since}`;
  const mins = Math.max(0, Math.round((Date.now() - d.getTime()) / 60000));
  if (mins < 60) return `for ${mins} min`;
  const h = Math.floor(mins / 60);
  return h < 48 ? `for ${h} h ${mins % 60} min` : `for ${Math.floor(h / 24)} days`;
}

async function loadOverview() {
  let o;
  try { o = await api(`/api/overview?name=${encodeURIComponent(NAME)}`); } catch (e) { showDisconnected(e.message); return; }
  lastOverview = o;
  const svc = o.service || {};
  const running = svc.active === "active";
  // Up if it answers the server-browser query, or the admin connection (RCON) lists its players.
  const answering = !!o.info || Array.isArray(o.players);
  let state = "Stopped", cls = "fail";
  if (running && answering) { state = "Online"; cls = "ok"; }
  else if (running) { state = "Starting"; cls = "warn"; }
  else if (svc.active === "activating") { state = "Starting"; cls = "warn"; }
  $("state-pill").textContent = state;
  $("state-pill").className = `pill ${cls}`;
  $("ov-state").textContent = state;
  $("ov-state").className = `value ${cls}`;
  $("ov-since").textContent = running ? fmtSince(svc.since) : "players cannot join";
  document.querySelector('[data-act="start"]').disabled = running;
  document.querySelector('[data-act="stop"]').disabled = !running;
  document.querySelector('[data-act="restart"]').disabled = !running;

  $("srv-name").textContent = o.info ? o.info.name : `Server "${o.name}"`;
  document.title = `${$("srv-name").textContent} · admin`;
  const pub = o.status && o.status.udp_ip ? (o.status.udp_ip.match(/public ip: ([\d.]+)/) || [])[1] : "";
  const where = o.public_address ? `connect ${o.public_address}`
    : o.platform === "windows" ? `this PC, ${o.lan_ip || "LAN"}:${o.port} (add your playit address in Settings)`
    : pub ? `connect ${pub}:${o.port}` : `port ${o.port}`;
  const arm = /^(aarch64|arm64)$/i.test(o.machine_arch || "");
  const host = o.platform === "windows" ? "Windows PC" : arm ? "ARM (box64)" : "Linux";
  $("srv-sub").textContent = `${where} · CS:S ${o.arch === "x86" ? "32-bit" : "64-bit"} on ${host}`;

  const humans = (o.players || []).filter((p) => !p.bot).length;
  const bots = (o.players || []).filter((p) => p.bot).length;
  $("ov-players").textContent = o.info ? `${o.info.players} / ${o.info.max_players}` : "-";
  $("ov-bots").textContent = o.players ? `${humans} people, ${bots} bots` : "";
  $("ov-map").textContent = o.info ? o.info.map : "-";
  $("ov-map").title = o.info ? o.info.map : "";
  const fps = o.stats && typeof o.stats.fps === "number" ? o.stats.fps : null;
  $("ov-fps").textContent = fps === null ? "-" : fps.toFixed(1);
  $("ov-fps").className = "value " + (fps === null ? "" : fps >= 60 ? "ok" : fps >= 45 ? "warn" : "fail");
  $("ov-fps-hint").textContent = fps === null ? "updates per second (aim for 66)" : fps >= 60 ? "smooth (aim for 66)" : "server is struggling: see Health check";

  const sel = $("map-select");
  const cur = o.info ? o.info.map : "";
  if (sel.dataset.maps !== JSON.stringify(o.maps)) {
    sel.replaceChildren(...o.maps.map((m) => el("option", { value: m }, m)));
    sel.dataset.maps = JSON.stringify(o.maps);
  }
  if (cur && document.activeElement !== sel) sel.value = cur;
  $("bots-n").max = String(o.slots || 64);
  if (document.activeElement !== $("bots-n")) $("bots-n").value = String(bots);
  $("fastdl-btn").hidden = !o.fastdl;
  if (!$("tab-players").hidden) renderPlayers(o.players);
  renderAbout(o, arm);
}

// The panel lost its connection (SSH tunnel closed, panel stopped): say so instead of showing old numbers.
function showDisconnected(msg) {
  if (!$("signin").hidden) return;
  $("srv-sub").textContent = `Lost the connection to the panel (${msg}). It retries every 10 seconds; `
    + "if it stays like this, close this tab and open the panel again.";
  $("state-pill").textContent = "Not connected";
  $("state-pill").className = "pill";
  $("ov-state").textContent = "Unknown";
  $("ov-state").className = "value";
  $("ov-since").textContent = "the panel lost its connection";
  for (const id of ["ov-players", "ov-map", "ov-fps"]) { $(id).textContent = "-"; $(id).className = $(id).className.replace(/ (ok|warn|fail)$/, ""); }
  $("ov-bots").textContent = "";
  document.querySelectorAll("[data-act]").forEach((b) => { b.disabled = true; });
}

function renderAbout(o, arm) {
  const rows = [
    ["Server name", o.info ? o.info.name : "-"],
    ["Instance", o.name],
    ["Game port", String(o.port)],
    ["Max players", String(o.slots)],
    ["Runs on", o.platform === "windows" ? `this Windows PC (${o.lan_ip})` : arm ? "Linux ARM server (box64)" : `Linux server (${o.machine_arch || "x86_64"})`],
    ["Public address", o.public_address || "not set"],
    ["Server build", o.arch === "x86" ? (arm ? "32-bit (box32 mode)" : "32-bit") : "64-bit"],
    ...(arm ? [["box64 settings", o.box64_profile || "tuned"]] : []),
    ["Game version", o.info ? o.info.version : "-"],
    ["SteamID / VAC", o.info ? (o.info.vac ? "VAC secured" : "not VAC secured") : "-"],
    ["Fast map downloads", o.fastdl ? "on" : "off"],
  ];
  $("about").replaceChildren(...rows.flatMap(([k, v]) => [el("dt", {}, k), el("dd", {}, v)]));
}

document.querySelectorAll("[data-act]").forEach((b) => b.addEventListener("click", async () => {
  const a = b.dataset.act;
  if (a === "stop" && !confirm("Stop the server? Everyone is disconnected and nobody can join until you start it again.")) return;
  if (a === "restart" && !confirm("Restart the server? Players are disconnected for about 10 seconds.")) return;
  await act(a, {}, b).catch(() => {});
  setTimeout(loadOverview, 1500);
}));

$("map-go").addEventListener("click", async (ev) => {
  const m = $("map-select").value;
  if (!m || !confirm(`Change the map to ${m}?`)) return;
  await act("changelevel", { map: m }, ev.currentTarget).catch(() => {});
  setTimeout(loadOverview, 3000);
});
$("say-go").addEventListener("click", async (ev) => {
  const msg = $("say-text").value.trim();
  if (!msg) return;
  await act("say", { message: msg }, ev.currentTarget).then(() => { $("say-text").value = ""; }).catch(() => {});
});
$("say-text").addEventListener("keydown", (e) => { if (e.key === "Enter") $("say-go").click(); });
$("bots-go").addEventListener("click", async (ev) => {
  await act("bots", { count: Number($("bots-n").value) }, ev.currentTarget).catch(() => {});
  setTimeout(loadOverview, 2000);
});
$("sm-refresh").addEventListener("click", async (ev) => {
  const r = await act("sm_refresh", {}, ev.currentTarget).catch(() => null);
  if (r) toast("Plugins reloaded.");
});

// ---------------------------------------------------------------- jobs
document.querySelectorAll("[data-job]").forEach((b) => b.addEventListener("click", async () => {
  if (b.dataset.confirm && !confirm(b.dataset.confirm)) return;
  const r = await act("job", { kind: b.dataset.job }, b).catch(() => null);
  if (r && r.job) followJob(r.job, b);
}));

async function followJob(id, button) {
  const out = $("job-out");
  out.hidden = false;
  button.disabled = true;
  for (;;) {
    let j;
    try { j = await api(`/api/job?id=${id}`); } catch (e) { out.textContent += `\n${e.message}`; break; }
    out.textContent = `${j.title}\n\n${j.output}`;
    out.scrollTop = out.scrollHeight;
    if (!j.running) {
      out.textContent += j.exit === 0 ? "\nFinished successfully." : `\nFinished with an error (exit code ${j.exit}). See the lines above.`;
      toast(j.exit === 0 ? `${j.title}: done` : `${j.title}: failed`, j.exit !== 0);
      break;
    }
    await new Promise((r) => setTimeout(r, 1500));
  }
  button.disabled = false;
  loadOverview();
}

// ---------------------------------------------------------------- players
function renderPlayers(players) {
  const body = $("players-body");
  if (!players) {
    body.replaceChildren(el("tr", {}, el("td", { colspan: "5" }, "Player list unavailable: the admin connection (RCON) is not working. See Health check.")));
    $("players-empty").hidden = true;
    return;
  }
  const humans = players.filter((p) => !p.bot);
  const botsN = players.length - humans.length;
  $("players-empty").hidden = humans.length > 0;
  $("players-empty").textContent = botsN ? `No people online, only ${botsN} bot(s).` : "Nobody is playing right now.";
  body.replaceChildren(...humans.map((p) => el("tr", {},
    el("td", {}, p.name),
    el("td", { class: "hide-sm" }, p.steamid),
    el("td", { class: "hide-sm" }, p.connected || "-"),
    el("td", { class: "nowrap" }, p.ping === null ? "-" : `${p.ping} ms`),
    el("td", { class: "actions" },
      el("button", { class: "btn sm", onclick: (e) => kick(p, e.currentTarget) }, "Kick"), " ",
      el("button", { class: "btn sm danger", onclick: () => ban(p) }, "Ban")),
  )));
}

async function kick(p, button) {
  const reason = prompt(`Kick ${p.name}? Optional reason shown to them:`, "");
  if (reason === null) return;
  await act("kick", { userid: p.userid, reason }, button).catch(() => {});
  loadOverview();
}

function ban(p) {
  const d = $("ban-dialog");
  $("ban-name").textContent = p.name;
  $("ban-reason").value = "";
  d.onclose = async () => {
    if (d.returnValue !== "ok") return;
    await act("ban", { userid: p.userid, minutes: Number($("ban-len").value), reason: $("ban-reason").value }, null, $("players-body")).catch(() => {});
    loadOverview();
  };
  d.showModal();
}

// ---------------------------------------------------------------- health
const STATUS_LABEL = { ok: "Good", warn: "Worth a look", fail: "Problem", info: "FYI" };

async function runDiagnostics() {
  const btn = $("diag-run");
  btn.disabled = true;
  btn.textContent = "Checking...";
  $("diag-summary").replaceChildren(el("span", { class: "muted" }, "Running all checks. This takes a few seconds."));
  try {
    const d = await api(`/api/diagnostics?name=${encodeURIComponent(NAME)}&outside=${encodeURIComponent(OUTSIDE)}`);
    const s = d.summary;
    $("diag-summary").replaceChildren(
      el("span", { class: "pill ok" }, `${s.ok} good`),
      el("span", { class: "pill warn" }, `${s.warn} worth a look`),
      el("span", { class: "pill fail" }, `${s.fail} problems`),
      el("span", { class: "pill" }, `${s.info} FYI`),
      el("span", { class: "muted" }, `Checked in ${d.elapsed} s. Click any line for an explanation.`),
    );
    // Problems and warnings first, then everything else in its group.
    const attention = d.checks.filter((c) => c.status === "fail" || c.status === "warn")
      .sort((a, b) => (a.status === "fail" ? 0 : 1) - (b.status === "fail" ? 0 : 1));
    const rest = d.checks.filter((c) => !attention.includes(c));
    const groups = attention.length ? [el("div", { class: "group" }, el("h3", {}, "Needs attention"), ...attention.map(renderCheck))] : [];
    for (const g of [...new Set(rest.map((c) => c.group))]) {
      const items = rest.filter((c) => c.group === g);
      groups.push(el("div", { class: "group" }, el("h3", {}, g), ...items.map(renderCheck)));
    }
    $("diag-groups").replaceChildren(...groups);
  } catch (e) {
    $("diag-summary").replaceChildren(el("span", { class: "pill fail" }, e.message));
  } finally {
    btn.disabled = false;
    btn.textContent = "Run check again";
  }
}

function renderCheck(c) {
  const det = el("details", { class: `chk ${c.status}` },
    el("summary", {},
      el("span", { class: "st" }, STATUS_LABEL[c.status]),
      el("span", { class: "ct" }, c.title, el("span", { class: "cr" }, c.result)),
      el("span", { class: "more" }, "What does this mean?")),
    el("div", { class: "body" },
      el("h4", {}, "What this is"), el("p", {}, c.explain),
      c.fix ? el("h4", {}, "How to fix it") : null,
      c.fix ? el("p", { class: "fix" }, c.fix) : null,
      c.detail ? el("h4", {}, "Technical details") : null,
      c.detail ? el("pre", { class: "term" }, c.detail) : null));
  if (c.status === "fail") det.open = true;
  return det;
}

$("diag-run").addEventListener("click", runDiagnostics);
$("diag-report").addEventListener("click", async () => {
  try {
    const res = await fetch(`/api/report?name=${encodeURIComponent(NAME)}&outside=${encodeURIComponent(OUTSIDE)}`, { headers: { "X-Panel-Token": TOKEN } });
    if (!res.ok) throw new Error("Could not build the report");
    const blob = await res.blob();
    const name = (res.headers.get("Content-Disposition") || "").match(/filename="([^"]+)"/);
    const a = el("a", { href: URL.createObjectURL(blob), download: name ? name[1] : "diagnostic.md" });
    document.body.append(a);
    a.click();
    a.remove();
    toast("Report downloaded. It hides IP addresses and passwords, so it is safe to share.");
  } catch (e) { toast(e.message, true); }
});

// ---------------------------------------------------------------- console
async function loadLogs() {
  try {
    const r = await api(`/api/logs?name=${encodeURIComponent(NAME)}&lines=300`);
    const out = $("log-out");
    const atBottom = out.scrollTop + out.clientHeight >= out.scrollHeight - 20;
    out.textContent = r.text || "(log is empty)";
    if (atBottom) out.scrollTop = out.scrollHeight;
  } catch (e) { $("log-out").textContent = e.message; }
}

$("rcon-go").addEventListener("click", async (ev) => {
  const cmd = $("rcon-cmd").value.trim();
  if (!cmd) return;
  const r = await act("rcon", { command: cmd }, ev.currentTarget).catch(() => null);
  if (r) { $("rcon-out").hidden = false; $("rcon-out").textContent = `> ${cmd}\n${r.output || "(no output)"}`; }
});
$("rcon-cmd").addEventListener("keydown", (e) => { if (e.key === "Enter") $("rcon-go").click(); });

// ---------------------------------------------------------------- settings
async function loadConfig() {
  try {
    const s = await api(`/api/settings?name=${encodeURIComponent(NAME)}`);
    if (document.activeElement !== $("public-addr")) $("public-addr").value = s.public_address || "";
  } catch (e) { /* settings are optional */ }
  try {
    const r = await api(`/api/config?name=${encodeURIComponent(NAME)}`);
    $("cfg-text").value = r.text;
    $("cfg-path").textContent = r.path;
  } catch (e) { toast(e.message, true); }
}
$("public-save").addEventListener("click", async (ev) => {
  const b = ev.currentTarget;
  b.disabled = true;
  clearError(b);
  try {
    const r = await api("/api/settings", { name: NAME, public_address: $("public-addr").value.trim() });
    toast(r.message);
    $("diag-groups").replaceChildren();
    loadOverview();
  } catch (e) { showError(b, e.message); } finally { b.disabled = false; }
});
$("cfg-save").addEventListener("click", async (ev) => {
  if (!confirm("Save server.cfg? The old version is kept as a backup.")) return;
  const b = ev.currentTarget;
  b.disabled = true;
  clearError(b);
  try {
    const r = await api("/api/config", { name: NAME, text: $("cfg-text").value });
    toast(r.message);
  } catch (e) { showError(b, e.message); } finally { b.disabled = false; }
});

// ---------------------------------------------------------------- start
async function init() {
  if (!TOKEN) { signedOut(); return; }
  let r;
  try { r = await api("/api/instances"); } catch (e) { $("srv-sub").textContent = e.message; return; }
  $("demo-banner").hidden = !r.demo;
  if (!r.instances.length) { $("srv-sub").textContent = "No servers installed yet. Run install.sh first."; return; }
  const sel = $("instance");
  sel.replaceChildren(...r.instances.map((i) => el("option", { value: i.name }, `${i.name} (port ${i.port})`)));
  sel.hidden = r.instances.length < 2;
  NAME = r.instances[0].name;
  sel.addEventListener("change", () => { NAME = sel.value; $("diag-groups").replaceChildren(); loadOverview(); });
  await loadOverview();
  if (START_TAB !== "overview") showTab(START_TAB);
  setInterval(() => { if (!document.hidden) loadOverview(); }, 10000);
}
init();
