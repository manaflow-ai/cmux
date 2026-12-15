// Markdown tables from perf/results/*.json (bench.mjs).
//
//   node tests/browser-parity/perf/report.mjs before-cmux-dev after-cmux-dev after-cmux
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const runs = process.argv.slice(2).map((name) => ({ name, data: JSON.parse(fs.readFileSync(path.join(here, "results", `${name}.json`), "utf8")) }));

// label -> page -> result, one column per tool and run. A column exists only
// for tools a run recorded, so runs without the older reference B AX entries (or
// pages a tool skipped) leave no column or an empty cell.
const columns = [];
for (const { name, data } of runs) {
  const tools = new Map();
  for (const [page, r] of Object.entries(data.pages)) {
    const byTool = r && r.tools ? r.tools : { [data.backend]: r };
    for (const [tool, v] of Object.entries(byTool)) {
      if (!tools.has(tool)) tools.set(tool, {});
      tools.get(tool)[page] = v;
    }
  }
  const names = { cmux: "cmux app", "cmux-dev": "cmux dev" };
  const when = name.split("-")[0];
  for (const [tool, pages] of tools) columns.push({ label: `${names[tool] || tool}${when === "ref" ? "" : ` ${when}`}`, pages, tokenizer: data.tokenizer || "unknown tokenizer" });
}
const pages = [...new Set(runs.flatMap((r) => Object.keys(r.data.pages)))];
const n = (v) => (v === undefined || v === null || Number.isNaN(v) ? "" : Math.round(v).toLocaleString("en-US"));
const cell = (v, f) => (!v ? "" : v.error ? "error" : f(v));

const table = (title, f, label = (c) => c.label) => {
  const out = [`### ${title}`, "", `| Page | ${columns.map(label).join(" | ")} |`, `| --- | ${columns.map(() => "---:").join(" | ")} |`];
  for (const p of pages) out.push(`| ${p} | ${columns.map((c) => cell(c.pages[p], f)).join(" | ")} |`);
  return out.join("\n");
};

console.log(table("Snapshot time, p50 (ms; first snapshot in parentheses)", (v) => (v.p50 === undefined ? "" : `${n(v.p50)} (${n(v.firstMs)})`)));
console.log();
console.log(table("Snapshot time, p95 (ms)", (v) => n(v.p95)));
console.log();
console.log(table("Snapshot samples (recorded)", (v) => n(v.runs?.length)));
console.log();
const tokenLabel = (c) => `${c.label} (${c.tokenizer})`;
console.log(table("Printed tokens (first snapshot)", (v) => n(v.printedTokens), tokenLabel));
console.log();
console.log(table("Full tree tokens (first snapshot)", (v) => n(v.treeTokens), tokenLabel));
console.log();
console.log(table("Printed characters (what the agent reads by default)", (v) => n(v.printedChars ?? v.printedBytes)));
console.log();
console.log(table("Full tree characters", (v) => n(v.treeChars ?? v.treeBytes)));
console.log();
console.log(table("Snapshot after one change (ms)", (v) => n(v.diff && v.diff.snapMs)));
console.log();
console.log(table("Ref to text through a locator (ms)", (v) => n(v.locatorMs)));
