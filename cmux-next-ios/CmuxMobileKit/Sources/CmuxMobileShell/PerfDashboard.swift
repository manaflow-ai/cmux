// DEBUG and Demo builds only: the performance dashboard's page (Settings > Developer > Performance).
#if os(iOS) && DEBUG
/// The page `PerfServer` answers at `/`: one self-contained document (no outside script, font or
/// image) that reads `/api/samples` once a second and draws the app's CPU, memory, frames and the
/// Workspaces list's work as small charts on one time axis, with the stress bench's controls,
/// its runs and the monitor's events. `?demo=1` draws made-up numbers, marked as such, to look at
/// the page without a phone (`running`: a bench in progress, `lost`: the phone stopped answering,
/// `hover`: the crosshair and its tooltips).
enum PerfDashboard {
    static let html = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>cmux iPhone performance</title>
<style>
:root {
  color-scheme: light dark;
  --bg: #ffffff; --panel: #ffffff; --text: #191919; --text2: #666666; --grid: #e7e7e7; --ring: rgba(11,11,11,0.10);
  --s1: #257de0; --s2: #f47230; --s3: #00b894; --band: rgba(11,11,11,0.06); --wash: rgba(11,11,11,0.04);
  --good: #0aac23; --critical: #dc3c3d; --warning: #fbb315; --goodtext: #006c10; --badtext: #b3261e;
}
@media (prefers-color-scheme: dark) {
  :root {
    --bg: #191919; --panel: #191919; --text: #efefef; --text2: #9c9c9c; --grid: #303030; --ring: rgba(255,255,255,0.10);
    --s1: #338ced; --s2: #e76624; --s3: #00a888; --band: rgba(255,255,255,0.07); --wash: rgba(255,255,255,0.05);
    --goodtext: #53c556; --badtext: #ff8a80;
  }
}
* { box-sizing: border-box; }
body { margin: 0; background: var(--bg); color: var(--text); font: 13px/1.4 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif; }
main { max-width: 1500px; margin: 0 auto; padding: 20px 24px 48px; }
h1 { font-size: 20px; font-weight: 600; margin: 0; }
h2 { font-size: 13px; font-weight: 600; margin: 28px 0 8px; }
.sub { color: var(--text2); }
.num { font-variant-numeric: tabular-nums; }
header { display: flex; align-items: baseline; gap: 12px; flex-wrap: wrap; }
.status { margin-left: auto; display: flex; align-items: center; gap: 6px; color: var(--text2); }
.dot { width: 8px; height: 8px; border-radius: 50%; background: var(--text2); }
.dot.live { background: var(--good); }
.dot.lost { background: var(--critical); }
.badge { border: 1px solid var(--ring); border-radius: 4px; padding: 1px 6px; font-size: 11px; font-weight: 600; }
.controls { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; margin: 16px 0 4px; padding: 10px 12px; border: 1px solid var(--ring); border-radius: 8px; }
.controls .spacer { flex: 1; }
select, button { font: inherit; color: var(--text); background: var(--bg); border: 1px solid var(--ring); border-radius: 6px; padding: 5px 10px; }
button { cursor: pointer; font-weight: 600; }
button.primary { background: var(--s1); border-color: transparent; color: #ffffff; }
button.stop { background: var(--critical); border-color: transparent; color: #ffffff; }
button:disabled { opacity: 0.45; cursor: default; }
label { display: inline-flex; align-items: center; gap: 6px; }
.tiles { display: grid; grid-template-columns: repeat(auto-fit, minmax(150px, 1fr)); gap: 10px; margin-top: 14px; }
.tile { border: 1px solid var(--ring); border-radius: 8px; padding: 10px 12px; min-width: 0; }
.tile .k { color: var(--text2); font-size: 12px; }
.tile .v { font-size: 24px; font-weight: 600; font-variant-numeric: tabular-nums; line-height: 1.25; white-space: nowrap; }
.tile .v small { font-size: 12px; font-weight: 400; color: var(--text2); margin-left: 3px; }
.tile .d { color: var(--text2); font-size: 12px; overflow-wrap: anywhere; }
.ok { color: var(--goodtext); font-weight: 600; }
.bad { color: var(--badtext); font-weight: 600; }
.charts { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(440px, 100%), 1fr)); gap: 10px; margin-top: 10px; }
.chart { border: 1px solid var(--ring); border-radius: 8px; padding: 10px 12px 6px; min-width: 0; position: relative; }
.chart .head { display: flex; align-items: baseline; gap: 8px; flex-wrap: wrap; }
.chart .title { font-weight: 600; }
.legend { display: flex; flex-wrap: wrap; justify-content: flex-end; gap: 2px 12px; margin-left: auto; color: var(--text2); font-size: 12px; }
.legend i, .tip i { display: inline-block; width: 10px; height: 2px; border-radius: 1px; vertical-align: middle; margin-right: 5px; }
svg { display: block; width: 100%; height: 150px; overflow: visible; }
svg text { fill: var(--text2); font-size: 11px; font-variant-numeric: tabular-nums; }
.gridline { stroke: var(--grid); stroke-width: 1; shape-rendering: crispEdges; }
.line { fill: none; stroke-width: 2; stroke-linejoin: round; stroke-linecap: round; }
.c0 { stroke: var(--s1); } .c1 { stroke: var(--s2); } .c2 { stroke: var(--s3); }
.b0 { background: var(--s1); } .b1 { background: var(--s2); } .b2 { background: var(--s3); }
.f0 { fill: var(--s1); } .f1 { fill: var(--s2); } .f2 { fill: var(--s3); }
.band { fill: var(--band); }
.limit { stroke: var(--text2); stroke-width: 1; stroke-dasharray: 3 3; }
.cross { stroke: var(--text2); stroke-width: 1; }
.ring { stroke: var(--panel); stroke-width: 2; }
.tip { position: absolute; pointer-events: none; background: var(--panel); border: 1px solid var(--ring); border-radius: 6px; padding: 6px 8px; font-size: 12px; box-shadow: 0 2px 10px rgba(0,0,0,0.12); white-space: nowrap; z-index: 2; display: none; }
.tip b { font-variant-numeric: tabular-nums; }
table { border-collapse: collapse; width: 100%; font-size: 12px; }
th { text-align: left; font-weight: 600; color: var(--text2); padding: 5px 10px 5px 0; border-bottom: 1px solid var(--grid); white-space: nowrap; }
td { padding: 5px 10px 5px 0; border-bottom: 1px solid var(--grid); vertical-align: top; }
td.n, th.n { text-align: right; font-variant-numeric: tabular-nums; }
.scroll { max-height: 340px; overflow: auto; border: 1px solid var(--ring); border-radius: 8px; padding: 2px 12px; }
.empty { color: var(--text2); padding: 12px 0; }
.kind { display: inline-block; min-width: 46px; }
</style>
</head>
<body>
<main>
<header>
  <h1>cmux iPhone performance</h1>
  <span class="sub" id="device"></span>
  <span class="badge" id="demo" hidden>Simulated data</span>
  <span class="status"><span class="dot" id="dot"></span><span id="status">Waiting for the phone</span></span>
</header>

<div class="controls">
  <strong>Stress bench</strong>
  <select id="preset" aria-label="Load"></select>
  <select id="seconds" aria-label="Run for">
    <option value="30">30 s</option><option value="60" selected>60 s</option><option value="180">3 min</option>
    <option value="600">10 min</option><option value="0">Until stopped</option>
  </select>
  <label>Scroll for me <select id="scroll"><option value="0">No</option><option value="1">Skim</option><option value="hard">Hard (flings, turns, crawls)</option><option value="knob">By the scroll indicator (drags, jumps)</option></select></label>
  <label><input type="checkbox" id="whole"> Every workspace at once (no pages)</label>
  <label>Tabs a workspace <select id="tabs"><option value="1">1</option><option value="4">4, in two panes</option></select></label>
  <button class="primary" id="start">Start</button>
  <button class="stop" id="stop" hidden>Stop</button>
  <span class="sub num" id="running"></span>
  <span class="spacer"></span>
  <label class="sub">Show <select id="range" aria-label="Time range">
    <option value="60">1 min</option><option value="300" selected>5 min</option><option value="600">10 min</option><option value="3600">1 hour</option>
  </select></label>
  <button id="download">Download data</button>
</div>

<div class="tiles" id="tiles"></div>
<div class="charts" id="charts"></div>

<h2>Workspaces list loads <span class="sub" style="font-weight:400">each Mac's last list loads, from the launch (or the return to the front) to the moment "Updating…" goes: the link, the daemon channel, the setup with the first page, the rest of the pages, applying the rows, the order and pins read after; with the bytes on the wire and after inflate, and what the phone and Mac agreed on</span></h2>
<div class="scroll" id="listloads"><div class="empty">No list load yet. Open Workspaces, or relaunch the app.</div></div>

<h2>Bench runs</h2>
<div class="scroll" id="runs"></div>

<h2>Disk speed <span class="sub" style="font-weight:400">the Macs' rows on disk (the SQLite table the list uses, beside the file it replaced, 10,000 rows) and the list's launch cache through a save, a change, a reorder and a launch (5,000 workspaces), timed on this phone on scratch copies</span></h2>
<div class="controls"><button id="disk">Run disk test</button><span class="sub num" id="diskstate"></span></div>
<div class="scroll" id="diskspeed"><div class="empty">Not run yet. It takes a few seconds and does not touch the list.</div></div>
<div class="scroll" id="diskcache" style="margin-top:10px" hidden></div>

<h2>What held the main thread <span class="sub" style="font-weight:400">every hold of 12 ms and over (a single late frame too) since the monitor started or the bench run began, its time shared among the stacks taken through it (one every 4 ms) and added up by the app's innermost function on each; the most time first</span></h2>
<div class="scroll" id="causes"></div>

<h2>Events <span class="sub" style="font-weight:400">stalls over 25 ms, what the main thread was running when held over 25 ms (stack, innermost first), layout shifts, the list's pages (wall: the scroll reached the end of the rows held before the next page came; top: a status bar tap from another page), memory jumps and warnings, bench starts and stops; newest first</span></h2>
<div class="scroll" id="events"></div>
</main>

<script>
"use strict";
const $ = (id) => document.getElementById(id);
const demoMode = new URLSearchParams(location.search).get("demo");
const demo = demoMode !== null;
const S = { samples: [], events: [], causes: [], state: null, seq: 0, eventSeq: 0, range: 300, hover: null, lastAnswer: 0, busy: false };

const CHARTS = [
  { id: "cpu", title: "CPU", unit: "% of one core", soft: 100, series: [["cpu", "Whole app"], ["cpuMain", "Main thread"]] },
  { id: "mem", title: "Memory", unit: "MB", fit: true, series: [["memMB", "Footprint"], ["heapMB", "The app's own allocations"]] },
  { id: "fps", title: "Frames drawn", unit: "per second", soft: 60, series: [["fps", "Frames"]] },
  { id: "hitch", title: "Late-frame time", unit: "ms per second", soft: 20, limit: 10, series: [["hitchMs", "Late-frame time"]] },
  { id: "frame", title: "Longest frame", unit: "ms", soft: 50, limit: 100, series: [["worstFrameMs", "Longest frame"]] },
  { id: "shift", title: "Layout shift", unit: "pt, the worst frame of each second", soft: 2, limit: 0.5, stems: true, series: [["maxShift", "Row moved by itself"]] },
  { id: "apply", title: "List apply time", unit: "ms of main thread per second", soft: 20, series: [["applyMs", "Apply time"]] },
  { id: "churn", title: "List changes", unit: "per second", soft: 10, series: [["applies", "List applies"], ["writes", "Store writes (bench)"], ["cells", "Cells filled"]] },
  { id: "wait", title: "Change to screen", unit: "ms, p95 (bench)", soft: 100, limit: 250, series: [["writeToApplyP95", "Wait for the list"]] },
  { id: "backlog", title: "Events waiting", unit: "the Mac's events not yet read (bench)", soft: 1000, series: [["backlog", "Waiting"]] },
  { id: "rows", title: "Workspaces", unit: "rows", soft: 100, series: [["rows", "In the store"], ["listRows", "Rows in the list"], ["listLimit", "The list's window (workspaces at most)"]] },
  { id: "from", title: "List window", unit: "place of its first workspace", soft: 100, series: [["listFrom", "Window starts at"]] },
  { id: "pos", title: "List position", unit: "screens from the top", soft: 5, series: [["listScreens", "Scrolled"]] },
  { id: "views", title: "List views", unit: "cells in use or kept for reuse", soft: 30, series: [["listViews", "Views"], ["listHidden", "Kept for reuse"], ["listOff", "Drawing a row off screen"]] },
  { id: "contents", title: "Workspace contents (tabs, panes, screens)", unit: "workspaces", soft: 100, series: [["contentRows", "In memory"], ["contentDiskRows", "On disk only"]] },
  { id: "contentops", title: "Contents moved", unit: "workspaces per second", soft: 10, series: [["contentReads", "Read back, a caller waited"], ["contentPrepared", "Read back ahead of the scroll"], ["contentWrites", "Written out"]] },
  { id: "disk", title: "The Macs' rows", unit: "rows", soft: 100, series: [["rawRows", "In memory"], ["diskRows", "On disk"]] },
  { id: "disksize", title: "On disk", unit: "MB", soft: 1, series: [["diskMB", "The Macs' rows"], ["cacheMB", "The list's launch cache"], ["contentMB", "Workspace contents"]] },
  { id: "diskops", title: "Disk activity", unit: "per second", soft: 10, series: [["diskReads", "Rows read back"], ["diskWrites", "Rows written"], ["cacheRows", "Launch cache rows written"]] },
  { id: "disktime", title: "Disk time", unit: "ms per second, off the main thread", soft: 10, series: [["diskReadMs", "Reading rows"], ["diskWriteMs", "Writing rows"], ["cacheSaveMs", "Saving the launch cache"]] },
  { id: "diskslow", title: "Slowest row read", unit: "ms, the slowest of each second", soft: 1, series: [["diskSlowestReadMs", "One of a Mac's rows"], ["contentSlowestReadMs", "One workspace's contents (a caller waited)"]] },
];
const THERMAL = ["Nominal", "Fair", "Serious", "Critical"];
const NS = "http://www.w3.org/2000/svg";
const fmt = (v, digits = 0) => v == null ? "–" : Number(v).toLocaleString("en-US", { maximumFractionDigits: digits, minimumFractionDigits: 0 });
const clock = (t) => new Date(t * 1000).toLocaleTimeString("en-GB");
const el = (name, attrs = {}, text) => {
  const node = document.createElementNS(NS, name);
  for (const key in attrs) node.setAttribute(key, attrs[key]);
  if (text != null) node.textContent = text;
  return node;
};
const esc = (text) => String(text).replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));

// One card per chart: a title, a legend when it has two series or more, the plot and its tooltip.
for (const chart of CHARTS) {
  const card = document.createElement("div");
  card.className = "chart";
  const legend = chart.series.length > 1
    ? `<span class="legend">${chart.series.map((s, i) => `<span><i class="b${i}"></i>${s[1]}</span>`).join("")}</span>` : "";
  card.innerHTML = `<div class="head"><span class="title">${chart.title}</span><span class="sub">${chart.unit}</span>${legend}</div>
    <svg role="img" aria-label="${chart.title}, ${chart.unit}"></svg><div class="tip"></div>`;
  $("charts").appendChild(card);
  chart.card = card;
  chart.svg = card.querySelector("svg");
  chart.tip = card.querySelector(".tip");
  chart.svg.addEventListener("mousemove", (event) => hover(chart, event));
  chart.svg.addEventListener("mouseleave", () => { S.hover = null; draw(); });
}

function niceMax(value) {
  if (value <= 0) return 1;
  const power = Math.pow(10, Math.floor(Math.log10(value)));
  for (const step of [1, 2, 2.5, 5, 10]) if (value <= step * power) return step * power;
  return 10 * power;
}

function visible() {
  const last = S.samples.length ? S.samples[S.samples.length - 1].t : Date.now() / 1000;
  const from = last - S.range;
  return { from, to: last, rows: S.samples.filter((s) => s.t >= from) };
}

function geometry(chart) {
  const width = chart.svg.clientWidth || 440, height = 150;
  return { width, height, left: 44, right: 8, top: 8, bottom: 20 };
}

function drawChart(chart, view) {
  const g = geometry(chart), svg = chart.svg, rows = view.rows;
  svg.setAttribute("viewBox", `0 0 ${g.width} ${g.height}`);
  svg.replaceChildren();
  const keys = chart.series.map((s) => s[0]);
  let top = chart.soft || 1, bottom = 0;
  for (const row of rows) for (const key of keys) top = Math.max(top, row[key] || 0);
  if (chart.limit && top >= chart.limit * 0.6) top = Math.max(top, chart.limit * 1.1);
  top = niceMax(top);
  if (chart.fit && rows.length) {
    // Every series fits, and a value a build does not send (0) is not the floor.
    const seen = rows.flatMap((r) => keys.map((k) => r[k]).filter((v) => v > 0));
    const low = seen.length ? Math.min(...seen) : 0;
    const step = niceMax((top - low) || 1) / 2;
    bottom = Math.max(0, Math.floor(low / step) * step);
    top = Math.max(top, bottom + 2 * step);
  }
  const x = (t) => g.left + (t - view.from) / (view.to - view.from) * (g.width - g.left - g.right);
  // Inside the plot: a mark never draws over the chart below.
  const y = (v) => g.top + (1 - (Math.min(top, Math.max(bottom, v)) - bottom) / (top - bottom)) * (g.height - g.top - g.bottom);
  chart.x = x; chart.y = y; chart.g = g;

  // The bench's runs, as bands behind the marks.
  let start = null, name = "";
  const band = (from, to, label) => {
    const x0 = Math.max(g.left, x(from)), x1 = Math.min(g.width - g.right, x(to));
    if (x1 <= x0) return;
    svg.appendChild(el("rect", { class: "band", x: x0, y: g.top, width: x1 - x0, height: g.height - g.top - g.bottom }));
    if (x1 - x0 > 60) svg.appendChild(el("text", { x: x0 + 4, y: g.top + 11 }, label.replace(/-\d+$/, "")));
  };
  rows.forEach((row, index) => {
    if (row.bench !== name) {
      if (name) band(start, rows[index - 1].t, name);
      name = row.bench; start = row.t;
    }
  });
  if (name && rows.length) band(start, rows[rows.length - 1].t, name);

  for (let i = 0; i <= 2; i++) {
    const value = bottom + (top - bottom) * i / 2, py = Math.round(y(value)) + 0.5;
    svg.appendChild(el("line", { class: "gridline", x1: g.left, x2: g.width - g.right, y1: py, y2: py }));
    svg.appendChild(el("text", { x: g.left - 6, y: py + 4, "text-anchor": "end" }, fmt(value, top - bottom < 10 ? 1 : 0)));
  }
  for (let i = 0; i <= 4; i++) {
    const t = view.from + (view.to - view.from) * i / 4;
    svg.appendChild(el("text", { x: x(t), y: g.height - 4, "text-anchor": i === 0 ? "start" : i === 4 ? "end" : "middle" }, clock(t)));
  }
  if (chart.limit && chart.limit <= top) {
    const py = Math.round(y(chart.limit)) + 0.5;
    svg.appendChild(el("line", { class: "limit", x1: g.left, x2: g.width - g.right, y1: py, y2: py }));
    svg.appendChild(el("text", { x: g.width - g.right, y: py - 4, "text-anchor": "end" }, `bar ${fmt(chart.limit, 1)}`));
  }
  chart.series.forEach(([key], index) => {
    if (chart.stems) {
      // A shift is one moment: a stem from the baseline, drawn only where there was one.
      for (const row of rows) {
        if (!(row[key] > 0)) continue;
        svg.appendChild(el("line", { class: `line c${index}`, x1: x(row.t), x2: x(row.t), y1: y(bottom), y2: y(row[key]) }));
      }
      return;
    }
    let path = "", previous = null;
    for (const row of rows) {
      // A gap of seconds is the app in the background: the line stops there.
      const pen = previous && row.t - previous.t < 3.5 ? "L" : "M";
      path += `${pen}${x(row.t).toFixed(1)},${y(row[key] || 0).toFixed(1)}`;
      previous = row;
    }
    if (path) svg.appendChild(el("path", { class: `line c${index}`, d: path }));
  });
  if (!rows.length) svg.appendChild(el("text", { x: g.left + 8, y: g.top + 18 }, "No samples yet"));

  const row = S.hover;
  if (row && row.t >= view.from) {
    const px = x(row.t);
    svg.appendChild(el("line", { class: "cross", x1: px, x2: px, y1: g.top, y2: g.height - g.bottom }));
    chart.series.forEach(([key], index) => {
      svg.appendChild(el("circle", { class: `ring f${index}`, cx: px, cy: y(row[key] || 0), r: 4 }));
    });
    chart.tip.innerHTML = `<div class="sub">${clock(row.t)}${row.bench ? " · " + esc(row.bench.replace(/-\d+$/, "")) : ""}</div>`
      + chart.series.map(([key, label], index) => `<div><i class="b${index}"></i>${label} <b>${fmt(row[key], 1)}</b></div>`).join("");
    chart.tip.style.display = "block";
    const tipWidth = chart.tip.offsetWidth, cardWidth = chart.card.clientWidth;
    chart.tip.style.left = `${px + 14 + tipWidth > cardWidth ? Math.max(0, px - tipWidth - 2) : px + 14}px`;
    chart.tip.style.top = "38px";
  } else {
    chart.tip.style.display = "none";
  }
}

function hover(chart, event) {
  if (!chart.x) return;
  const box = chart.svg.getBoundingClientRect(), view = visible();
  const t = view.from + (event.clientX - box.left - chart.g.left) / (chart.g.width - chart.g.left - chart.g.right) * (view.to - view.from);
  let best = null;
  for (const row of view.rows) if (!best || Math.abs(row.t - t) < Math.abs(best.t - t)) best = row;
  S.hover = best;
  draw();
}

function tile(label, value, unit, detail, cls = "") {
  return `<div class="tile"><div class="k">${label}</div><div class="v ${cls}">${value}<small>${unit}</small></div><div class="d">${detail}</div></div>`;
}

function drawTiles(view) {
  const last = S.samples[S.samples.length - 1];
  if (!last) { $("tiles").innerHTML = tile("Samples", "–", "", "Turn on Performance Monitor on the phone"); return; }
  const shown = view.rows.filter((r) => r.listShown);
  const shifts = shown.reduce((sum, r) => sum + r.shifts, 0), worst = Math.max(0, ...shown.map((r) => r.maxShift));
  const peak = Math.max(...view.rows.map((r) => r.memMB));
  const hitch = view.rows.reduce((sum, r) => sum + r.hitchMs, 0) / Math.max(1, view.rows.length);
  const shiftText = !shown.length ? `<span class="sub">–</span>` : shifts === 0 ? `<span class="ok">✓ None</span>` : `<span class="bad">✕ ${fmt(shifts)}</span>`;
  $("tiles").innerHTML = [
    tile("CPU", fmt(last.cpu), "%", `main thread ${fmt(last.cpuMain)}%`),
    tile("Memory", fmt(last.memMB), "MB", `peak ${fmt(peak)} · own ${fmt(last.heapMB || 0)} · ${last.availMB > 0 ? fmt(last.availMB) + " left" : "limit unknown"}`),
    tile("Frames", fmt(last.fps), "fps", `longest frame ${fmt(last.worstFrameMs)} ms`),
    tile("Late-frame time", fmt(last.hitchMs, 1), "ms/s", `avg ${fmt(hitch, 1)} · bar 10`),
    tile("Layout shifts", shiftText, "", !shown.length ? "Workspaces list not on screen" : shifts === 0 ? "the row being read never moved by itself" : `worst ${fmt(worst, 1)} pt · bar 0.5`),
    tile("Workspaces", fmt(last.rows), "rows", `list ${last.listShown ? (last.moving > 0 ? "scrolling" : "at rest") : "off screen"}${last.listLimit ? ` · holds ${fmt(Math.min(last.listLimit, last.rows))}` : ""}${last.contentDiskRows ? ` · ${fmt(last.contentDiskRows)} with contents on disk` : ""}`),
    tile("Disk", fmt((last.diskMB || 0) + (last.cacheMB || 0) + (last.contentMB || 0), 1), "MB", `${fmt(last.contentDiskRows || 0)} workspaces' contents on disk · ${fmt(view.rows.reduce((sum, r) => sum + (r.diskReads || 0) + (r.contentReads || 0) + (r.contentPrepared || 0), 0))} read back · slowest ${fmt(Math.max(0, ...view.rows.map((r) => Math.max(r.diskSlowestReadMs || 0, r.contentSlowestReadMs || 0))), 2)} ms`),
    tile("List work", fmt(last.applyMs, 1), "ms/s", `${fmt(last.applies)} applies · ${fmt(last.cells)} cells`),
    tile("Thermal", last.thermal >= 2 ? `<span class="bad">✕ ${THERMAL[last.thermal]}</span>` : `<span class="ok">✓ ${THERMAL[last.thermal] || "Nominal"}</span>`, "", "the phone's thermal state"),
  ].join("");
}

function drawRuns() {
  const runs = (S.state && S.state.runs) || [];
  if (!runs.length) { $("runs").innerHTML = `<div class="empty">No run yet. Start one above, or on the phone: Settings › Developer › Performance.</div>`; return; }
  // Every verdict any run holds, in the order first seen: a run cut short holds fewer.
  const names = [];
  for (const run of runs) for (const v of run.verdicts) if (!names.includes(v.name)) names.push(v.name);
  $("runs").innerHTML = `<table><thead><tr><th>Started</th><th>Load</th><th class="n">Seconds</th><th class="n">Rows</th>${names.map((n) => `<th>${esc(n)}</th>`).join("")}</tr></thead><tbody>`
    + runs.map((run) => `<tr><td class="num">${new Date(run.startedAt * 1000).toLocaleString("en-GB")}</td>
      <td><strong>${esc(run.title)}</strong>${run.autoScroll ? run.hardScroll ? " · scrolled hard by the bench" : " · scrolled by the bench" : ""}${run.wholeList ? " · no pages" : ""}<div class="sub">${esc(run.load)}</div></td>
      <td class="n">${fmt(run.seconds)}</td><td class="n">${fmt(run.rowsStart)} → ${fmt(run.rowsEnd)}</td>
      ${names.map((name) => { const v = run.verdicts.find((v) => v.name === name); return v ? `<td><span class="${v.pass ? "ok" : "bad"}">${v.pass ? "✓ Pass" : "✕ Fail"}</span><div class="sub">${esc(v.text)}</div></td>` : "<td>–</td>"; }).join("")}</tr>`).join("")
    + "</tbody></table>";
}

function drawEvents() {
  const events = S.events.slice(-200).reverse();
  if (!events.length) { $("events").innerHTML = `<div class="empty">Nothing yet.</div>`; return; }
  const unit = { stall: "ms", stack: "ms", shift: "pt", memory: "MB", page: "workspaces" };
  $("events").innerHTML = `<table><thead><tr><th>Time</th><th>Event</th><th class="n">Size</th><th>Detail</th></tr></thead><tbody>`
    + events.map((e) => `<tr><td class="num">${clock(e.t)}</td><td><span class="kind ${e.kind === "shift" || e.kind === "wall" ? "bad" : ""}">${esc(e.kind)}</span></td>
      <td class="n">${e.value ? fmt(e.value, 1) + " " + (unit[e.kind] || "") : ""}</td><td>${esc(e.detail)}</td></tr>`).join("") + "</tbody></table>";
}

function drawCauses() {
  const causes = S.causes || [];
  if (!causes.length) { $("causes").innerHTML = `<div class="empty">Nothing has held it yet.</div>`; return; }
  const all = causes.reduce((sum, c) => sum + c.totalMs, 0);
  $("causes").innerHTML = `<table><thead><tr><th>Cause</th><th class="n">Times</th><th class="n">Total</th><th class="n">Share</th><th class="n">Longest</th><th>Stack of its longest part of a hold, innermost first</th></tr></thead><tbody>`
    + causes.map((c) => `<tr><td>${esc(c.cause)}</td><td class="n">${fmt(c.count)}</td><td class="n">${fmt(c.totalMs, 1)} ms</td><td class="n">${fmt(all ? 100 * c.totalMs / all : 0)}%</td>
      <td class="n">${fmt(c.maxMs, 1)} ms</td><td class="sub">${esc(c.stack)}</td></tr>`).join("") + "</tbody></table>";
}

function drawControls() {
  const state = S.state;
  if (!state) return;
  $("device").textContent = `${state.device} · ${state.system} · ${state.app}`;
  if (!$("preset").options.length) {
    for (const preset of state.presets) {
      const option = document.createElement("option");
      option.value = preset.id;
      option.textContent = `${preset.title}: ${fmt(preset.rows)} rows, ${fmt(preset.agents)} busy`;
      $("preset").appendChild(option);
    }
    if (state.presets.some((p) => p.id === "aziz")) $("preset").value = "aziz";
  }
  const running = state.running;
  $("start").hidden = !!running;
  $("stop").hidden = !running;
  for (const id of ["preset", "seconds", "scroll", "whole"]) $(id).disabled = !!running;
  $("running").textContent = running
    ? `${running.title} · ${fmt(state.elapsed)} s${running.seconds > 0 ? " of " + fmt(running.seconds) : ""}`
    : state.error || "";
}

function drawStatus() {
  const age = Date.now() / 1000 - S.lastAnswer;
  const live = S.lastAnswer > 0 && age < 4;
  $("dot").className = "dot " + (live ? "live" : S.lastAnswer > 0 ? "lost" : "");
  // The bench starts on a phone that answers.
  $("start").disabled = !live;
  $("status").textContent = live ? (S.state && S.state.monitoring ? "Live" : "Connected · monitor off")
    : S.lastAnswer > 0 ? `No answer for ${fmt(age)} s. Is cmux in front on the phone?` : "Waiting for the phone";
}

function draw() {
  const view = visible();
  for (const chart of CHARTS) drawChart(chart, view);
  drawTiles(view);
}

function take(page) {
  S.state = page.state;
  // The app was relaunched: its numbering starts again, and the next read takes it from the start.
  const relaunched = S.boot !== undefined && page.state.boot !== S.boot;
  S.boot = page.state.boot;
  if (relaunched || page.state.sampleSeq < S.seq) { S.seq = 0; S.eventSeq = 0; }
  S.causes = page.causes || [];
  if (relaunched) { S.lastAnswer = Date.now() / 1000; drawControls(); drawRuns(); drawCauses(); drawStatus(); return; }
  for (const sample of page.samples || []) if (sample.seq > S.seq) { S.samples.push(sample); S.seq = sample.seq; }
  for (const event of page.events || []) if (event.seq > S.eventSeq) { S.events.push(event); S.eventSeq = event.seq; }
  if (S.samples.length > 3600) S.samples.splice(0, S.samples.length - 3600);
  if (S.events.length > 1000) S.events.splice(0, S.events.length - 1000);
  S.lastAnswer = Date.now() / 1000;
  draw(); drawControls(); drawRuns(); drawCauses(); drawEvents(); drawStatus();
}

async function poll() {
  // The status line counts the seconds without an answer, a read in flight or not.
  drawStatus();
  if (S.busy) return;
  S.busy = true;
  try {
    const query = S.seq > 0 ? `?since=${S.seq}&events=${S.eventSeq}` : "";
    // A read the phone never answers (it left the network) ends, so the next one can start.
    const response = await fetch(`/api/samples${query}`, { cache: "no-store", signal: AbortSignal.timeout(3000) });
    if (response.ok) take(await response.json());
  } catch (error) { /* the phone is away: the status line says so */ }
  S.busy = false;
  drawStatus();
}

async function post(path) {
  try {
    const response = await fetch(path, { method: "POST", headers: { "X-Cmux-Perf": "1" }, signal: AbortSignal.timeout(15000) });
    if (response.ok) { S.state = await response.json(); drawControls(); drawRuns(); }
  } catch (error) { $("running").textContent = "Can't reach the phone. Keep the app open and in front."; }
}

$("start").addEventListener("click", () => demo ? null : post(`/api/bench/start?preset=${encodeURIComponent($("preset").value)}&seconds=${$("seconds").value}&scroll=${$("scroll").value}&whole=${$("whole").checked ? 1 : 0}&tabs=${$("tabs").value}`));
$("stop").addEventListener("click", () => demo ? null : post("/api/bench/stop"));

function drawDisk(results) {
  if (!results.length) { $("diskspeed").innerHTML = `<div class="empty">The disk gave no result.</div>`; return; }
  const title = { sqlite: "SQLite table", file: "Append-only file" };
  const row = (label, unit, key, digits) => `<tr><td>${label}<div class="sub">${unit}</div></td>${results.map((r) => `<td class="n">${fmt(r[key], digits)}</td>`).join("")}</tr>`;
  $("diskspeed").innerHTML = `<table><thead><tr><th>${fmt(results[0].rows)} rows of ${fmt(results[0].bytesPerRow)} bytes</th>${results.map((r) => `<th class="n">${esc(title[r.kind] || r.kind)}</th>`).join("")}</tr></thead><tbody>`
    + row("Write every row", "ms, one write, as a whole list from the Mac", "writeAllMs", 1)
    + row("Read one row back", "microseconds, the median", "readMedianUs", 1)
    + row("Read one row back", "microseconds, 95 of 100 are faster", "readP95Us", 1)
    + row("Read one row back", "microseconds, the slowest", "readSlowestUs", 1)
    + row("Write rows again", "microseconds a row, 75 at a time", "rewriteUsPerRow", 1)
    + row("Write rows again", "ms, the slowest batch of 75", "rewriteSlowestBatchMs", 1)
    + row("On disk", "MB after the test", "megabytesOnDisk", 2)
    + "</tbody></table>";
}

// The launch cache's round trip: each line says what a pass is.
function drawCache(r) {
  const verdict = (ok) => ok ? `<span class="ok">✓ Pass</span>` : `<span class="bad">✕ Fail</span>`;
  const row = (label, sub, value, check) => `<tr><td>${label}<div class="sub">${sub}</div></td><td class="n">${value}</td><td>${check === undefined ? "" : verdict(check)}</td></tr>`;
  $("diskcache").hidden = false;
  $("diskcache").innerHTML = `<table><thead><tr><th>The launch cache, ${fmt(r.rows)} workspaces of four tabs</th><th class="n">Measured</th><th>Check</th></tr></thead><tbody>`
    + row("First save", "ms, every row written", fmt(r.firstSaveMs, 1))
    + row("On disk", "MB after the first save", fmt(r.megabytesOnDisk, 2))
    + row("Save after one workspace was renamed", "rows written (1 passes) · ms", `${fmt(r.oneChangeRowsWritten)} · ${fmt(r.oneChangeMs, 1)}`, r.oneChangeRowsWritten === 1)
    + row("Save after a workspace moved to the top", "rows written again (0 passes) · rows given a new place · ms", `${fmt(r.reorderRowsWritten)} · ${fmt(r.reorderRowsMoved)} · ${fmt(r.reorderMs, 1)}`, r.reorderRowsWritten === 0)
    + row("Next launch: the first screen", "rows read · ms on the main thread", `${fmt(r.firstScreenRows)} · ${fmt(r.firstScreenMs, 1)}`, r.firstScreenRows > 0 && r.firstScreenRows <= 80)
    + row("Next launch: the rest of the list", "rows · ms off the main thread", `${fmt(r.restRows)} · ${fmt(r.restMs, 1)}`)
    + row("Read back the same as saved", "rows that differ, are missing or are too many (0 passes)", fmt(r.rowsDiffering), r.rowsDiffering === 0)
    + (r.contents ? row(`Contents of ${fmt(r.contents.workspaces)} workspaces sent out of memory`, "how many waited on disk only (0 with the window off) · ms to read them all back · microseconds each",
                        `${fmt(r.contents.fromDisk)} · ${fmt(r.contents.readBackMs, 1)} · ${fmt(r.contents.readUs, 1)}`)
                  + row("Contents read back the same", "workspaces whose tabs differ · tabs the disk did not give back (0 and 0 pass)",
                        `${fmt(r.contents.differing)} · ${fmt(r.contents.lost)}`, r.contents.differing === 0 && r.contents.lost === 0) : "")
    + "</tbody></table>";
}

$("disk").addEventListener("click", async () => {
  if (demo) {
    drawCache({ rows: 5000, firstSaveMs: 310, megabytesOnDisk: 6.4, oneChangeRowsWritten: 1, oneChangeMs: 9.5, reorderRowsWritten: 0, reorderRowsMoved: 5000, reorderMs: 41,
                firstScreenRows: 46, firstScreenMs: 3.1, restRows: 4990, restMs: 180, rowsDiffering: 0,
                contents: { workspaces: 3000, fromDisk: 2000, readBackMs: 240, readUs: 120, differing: 0, lost: 0 } });
    drawDisk([
      { kind: "sqlite", rows: 10000, bytesPerRow: 1290, writeAllMs: 96, readMedianUs: 11, readP95Us: 19, readSlowestUs: 140, rewriteUsPerRow: 14, rewriteSlowestBatchMs: 1.8, megabytesOnDisk: 15.9 },
      { kind: "file", rows: 10000, bytesPerRow: 1290, writeAllMs: 14, readMedianUs: 6, readP95Us: 11, readSlowestUs: 95, rewriteUsPerRow: 2, rewriteSlowestBatchMs: 31, megabytesOnDisk: 13.1 },
    ]);
    $("diskstate").textContent = "Simulated numbers: this page has no phone to time.";
    return;
  }
  $("disk").disabled = true;
  $("diskstate").textContent = "Running…";
  try {
    const response = await fetch("/api/disk/bench", { method: "POST", headers: { "X-Cmux-Perf": "1" }, signal: AbortSignal.timeout(120000) });
    if (response.ok) {
      drawDisk(await response.json());
      const cache = await fetch("/api/disk/cache", { method: "POST", headers: { "X-Cmux-Perf": "1" }, signal: AbortSignal.timeout(120000) });
      if (cache.ok) drawCache(await cache.json());
      $("diskstate").textContent = cache.ok ? `Run at ${new Date().toLocaleTimeString("en-GB")}` : "The launch cache's scratch copy could not be read back.";
    } else $("diskstate").textContent = "The phone refused the test.";
  } catch (error) { $("diskstate").textContent = "Can't reach the phone. Keep the app open and in front."; }
  $("disk").disabled = false;
});
if (demoMode === "disk") $("disk").click();
$("range").addEventListener("change", () => { S.range = Number($("range").value); draw(); });
$("download").addEventListener("click", () => {
  const blob = new Blob([JSON.stringify({ state: S.state, samples: S.samples, events: S.events, causes: S.causes }, null, 1)], { type: "application/json" });
  const link = document.createElement("a");
  link.href = URL.createObjectURL(blob);
  link.download = `cmux-perf-${new Date().toISOString().replace(/[:.]/g, "-")}.json`;
  link.click();
  URL.revokeObjectURL(link.href);
});
window.addEventListener("resize", draw);

// Made-up numbers, marked as such in the header: the page without a phone.
function simulate() {
  $("demo").hidden = false;
  const now = Date.now() / 1000, samples = [], events = [];
  let mem = 182, rows = 96;
  for (let i = 300; i >= 0; i--) {
    const t = now - i, bench = i < 200 && (i > 80 || demoMode === "running") ? "aziz-1" : "", busy = bench ? 1 : 0, wave = Math.sin(i / 9);
    mem += busy ? 0.25 : -0.05; if (bench && rows < 545) rows = 545; if (!bench && i <= 80) rows = 96; if (bench) rows += i % 3 === 0 ? 1 : 0;
    const shift = bench && (i === 150 || i === 121) ? (i === 150 ? 3.5 : 1) : 0;
    const limit = bench ? (i > 160 ? 100 : i > 150 ? 200 : i > 100 ? 300 : 100) : 100, from = bench && i > 100 && i <= 140 ? (i > 120 ? 100 : 200) : 0, screens = bench ? (i > 160 ? 0.4 : i > 100 ? 9 : 0) : 0;
    samples.push({ seq: 301 - i, t, cpu: 6 + busy * 48 + wave * 5 + (i % 17 === 0 ? 30 : 0), cpuMain: 4 + busy * 31 + wave * 4, memMB: mem, availMB: 2900 - mem, heapMB: mem * 0.42,
      listLimit: limit, listFrom: from, listScreens: screens, listViews: 18 + busy * 4,
      contentRows: Math.min(rows, 1000), contentDiskRows: Math.max(0, rows - 1000), contentMB: Math.max(0, rows - 1000) * 0.0011,
      contentPrepared: busy && i % 5 === 0 ? 100 : 0, contentReads: busy && i % 23 === 0 ? 1 : 0, contentWrites: busy && i % 9 === 0 ? 100 : 0, contentSlowestReadMs: busy && i % 23 === 0 ? 0.11 : 0,
      rawRows: Math.min(rows, 300), diskRows: Math.max(0, rows - 300), diskMB: Math.max(0, rows - 300) * 0.0012, diskReads: busy && i % 7 === 0 ? 4 : 0,
      diskWrites: busy && i % 14 === 0 ? 75 : 0, diskReadMs: busy && i % 7 === 0 ? 0.3 : 0, diskWriteMs: busy && i % 14 === 0 ? 1.1 : 0, diskSlowestReadMs: busy && i % 7 === 0 ? 0.09 : 0,
      cacheSaves: busy && i % 2 === 0 ? 1 : 0, cacheRows: busy && i % 2 === 0 ? 38 : 0, cacheSaveMs: busy && i % 2 === 0 ? 14 : 0, cacheWrittenKB: busy && i % 2 === 0 ? 610 : 0, cacheMB: 0.31 + busy * 0.3,
      fps: 60 - busy * (2 + (i % 11 === 0 ? 9 : 0)), hitchMs: busy * (4 + (i % 11 === 0 ? 22 : 0)), worstFrameMs: 17 + busy * (i % 11 === 0 ? 58 : 6), lateFrames: busy,
      stalls: busy && i % 11 === 0 ? 1 : 0, stallMs: busy && i % 11 === 0 ? 46 : 0, thermal: 0, rows, listRows: Math.min(rows, limit) + 3, applies: busy * 8, applyMs: busy * (11 + wave * 3),
      applyMaxMs: busy * 4, cells: busy * 22, measures: busy * 3, inboxWhole: 0, inboxPatch: busy * 8, modelWhole: 0, modelPatch: busy * 8, rowBodies: busy * 22,
      shifts: shift ? 1 : 0, maxShift: shift, listShown: true, moving: i % 20 < 8 ? 0.6 : 0, bench, writes: busy * 80, writeToApplyP95: busy * (60 + wave * 20), backlog: Math.round(busy * (40 + wave * 30)) });
    if (shift) events.push({ seq: events.length + 1, t, kind: "shift", value: shift, detail: "at rest: row rig-ws-41 moved without the finger" });
    if (bench && i === 160) events.push({ seq: events.length + 1, t, kind: "page", value: 200, detail: `next page: the list holds workspaces 1 to 200 of ${rows}` });
    if (bench && i === 140) events.push({ seq: events.length + 1, t, kind: "page", value: 300, detail: `next page: the list holds workspaces 101 to 400 of ${rows}` });
    if (bench && i === 120) events.push({ seq: events.length + 1, t, kind: "page", value: 300, detail: `next page: the list holds workspaces 201 to 500 of ${rows}` });
    if (bench && i === 100) events.push({ seq: events.length + 1, t, kind: "page", value: 100, detail: `page before: the list holds workspaces 1 to 100 of ${rows}` });
    if (busy && i % 11 === 0) events.push({ seq: events.length + 1, t, kind: "stall", value: 46, detail: "at rest [ot 41 ms, apply 5 ms]" });
    if (busy && i % 44 === 0) events.push({ seq: events.length + 1, t, kind: "stack", value: 118, detail: "swift_retain (libswiftCore.dylib) ← Array.append (libswiftCore.dylib) ← WorkspaceInbox.patch(_:) ← WorkspacesListController.apply(_:)" });
  }
  const presets = [{ id: "light", title: "Light", rows: 120, agents: 8 }, { id: "aziz", title: "Aziz's Mac", rows: 545, agents: 40 }, { id: "worst", title: "Worst case", rows: 10000, agents: 500 }];
  const verdict = (name, pass, text) => ({ name, pass, text });
  const running = demoMode === "running" ? { id: "aziz", title: "Aziz's Mac", seconds: 300 } : null;
  take({ state: { device: "iPhone17,4", system: "iOS 27.2", app: "simulated", monitoring: true, presets, running, runID: running ? "aziz-1" : "", elapsed: running ? 200 : 0, sampleSeq: 301, eventSeq: events.length,
    runs: [{ id: "aziz-1", preset: "aziz", title: "Aziz's Mac", load: "545 rows, 40 busy at 2 Hz, +1 every 1 s", autoScroll: true, startedAt: now - 200, seconds: 120, rowsStart: 545, rowsEnd: 585,
      verdicts: [verdict("No layout shift", false, "2 frames moved it, the most 3.5 pt."), verdict("Smooth frames", true, "5.9 ms of late frames a second (bar 10), the worst second 26."),
        verdict("No long freeze", true, "Longest frame 75 ms (bar 100); 11 main-thread stalls over 25 ms."), verdict("CPU held", true, "54.2% of one core on average (bar 80), peak 89%; the main thread 35%."),
        verdict("Memory held", true, "182 MB at the start, peak 212, 209 at the end; iOS left 2688 MB at the least."), verdict("List keeps up", true, "A change waited at most 80 ms (p95) for the list (bar 250); 8 applies a second, 1.4 ms each.")] }] },
    samples, events, causes: demoMode === "empty" ? [] : [
      { cause: "WorkspacesListController.applyPending()", count: 41, totalMs: 1312.4, maxMs: 52.1, stack: "UIKitCore+0x1a2b3c ← UIKitCore+0x9f00 ← WorkspacesListController.applyOrder(_:animated:) ← WorkspacesListController.applyPending()" },
      { cause: "system: QuartzCore", count: 63, totalMs: 978.3, maxMs: 21.4, stack: "QuartzCore+0x4411 ← QuartzCore+0x90ac ← UIKitCore+0x55e0" },
      { cause: "WorkspaceInbox.patch(_:)", count: 18, totalMs: 402.7, maxMs: 118, stack: "swift_retain (libswiftCore.dylib+0x10) ← Array.append (libswiftCore.dylib+0x10) ← WorkspaceInbox.patch(_:)" }] });
  if (demoMode === "lost") { S.lastAnswer = now - 12; drawStatus(); }
  if (demoMode === "hover") { S.hover = S.samples[165]; draw(); }
}

const PHASE_COLORS = { connect: "#7a5af8", channel: "#9e77ed", setup: "#2e90fa", pages: "#f79009", apply: "#12b76a", reads: "#ee46bc", updating: "#98a2b3" };
const kb = (b) => b == null ? "–" : fmt(b / 1024, b < 10240 ? 1 : 0) + " KB";
function drawListLoads(loads) {
  if (!loads || !loads.length) return;
  const rows = loads.slice(-12).reverse();
  const longest = Math.max(1, ...rows.map((l) => (l.phasesEnd || 0)));
  let html = `<table><thead><tr><th>When</th><th>Mac</th><th>Kind</th><th>Network / path</th><th class="n">Rows</th><th class="n">Pages</th><th class="n">Wire</th><th class="n">Text</th><th>Agreed</th><th class="n">Total</th><th>Phases</th></tr></thead><tbody>`;
  for (const l of rows) {
    const phases = l.phases || [];
    const end = phases.length ? phases[phases.length - 1].endMs : 0;
    const bars = phases.map((p) => `<span title="${esc(p.name)} ${fmt(p.endMs - p.startMs)} ms" style="display:inline-block;height:12px;width:${Math.max(1, (p.endMs - p.startMs) / Math.max(end, 1) * 260)}px;background:${PHASE_COLORS[p.name] || "#888"}"></span>`).join("");
    const legend = phases.map((p) => `${esc(p.name)} ${fmt(p.endMs - p.startMs)}`).join(" · ");
    const caps = (l.capabilities || []).map((c) => c.replace("list-workspaces-", "").replace("-v1", "")).join(", ") || "none";
    html += `<tr><td>${new Date((l.startedAt + 978307200) * 1000).toLocaleTimeString("en-GB")}</td><td>${esc(String(l.macID).slice(0, 8))}</td><td>${esc(l.kind)} (${esc(l.attempt)})</td><td>${esc(l.network || "?")} / ${esc(l.path || "?")}</td><td class="n num">${fmt(l.rows)}</td><td class="n num">${fmt(l.pageCount)}</td><td class="n num">${kb(l.wireBytes)}</td><td class="n num">${kb(l.bytes)}</td><td>${esc(caps)}</td><td class="n num">${fmt(end)} ms</td><td><div>${bars}</div><div class="sub">${legend}; page waits ${fmt(l.pageWaitMs)} ms, transfer ${fmt(l.pageTransferMs)} ms${l.outcome !== "complete" ? "; " + esc(l.outcome) + (l.reason ? " (" + esc(l.reason) + ")" : "") : ""}</div></td></tr>`;
  }
  $("listloads").innerHTML = html + "</tbody></table>";
}
async function pollListLoads() {
  try {
    const r = await fetch("/api/listloads", { cache: "no-store" });
    if (r.ok) drawListLoads(await r.json());
  } catch (e) {}
}
if (demo) { simulate(); } else { poll(); setInterval(poll, 1000); pollListLoads(); setInterval(pollListLoads, 2000); }
</script>
</body>
</html>
"""#
}
#endif
