// l10n-allow-file: benchmark report, not shipped UI.
// Merges run.ts outputs (each OUT/baseline-mac.json) into the comparison's one table: one object per
// fixture x engine x phase (open | fling | stream-30cps | stream-firehose | stream-reading), the fling's two
// directions joined (bottom to top, then top to bottom), the renderer footprint after the streams on
// stream-reading, profile rows left out (profiles.json beside it keeps them). Later runs of the same cell win.
// --primary=ENGINE writes one object per fixture x phase instead (the comparison page indexes cells by fixture and
// phase): ENGINE's numbers flat, each other engine's under its own name. --rename=FROM:TO renames a fixture.
//
//   bun bench/metal-baseline/merge.ts [--primary=webkit] [--rename=FROM:TO]... OUT.json RUN_DIR...
import fs from "node:fs";
import path from "node:path";

type Row = Record<string, any> & { fixture: string; phase: string; engine: string };
const flags = process.argv.slice(2).filter((arg) => arg.startsWith("--"));
const [outFile, ...dirs] = process.argv.slice(2).filter((arg) => !arg.startsWith("--"));
const primary = flags.find((f) => f.startsWith("--primary="))?.slice("--primary=".length);
const renames = new Map(flags.filter((f) => f.startsWith("--rename=")).map((f) => f.slice("--rename=".length).split(":") as [string, string]));
if (!outFile || !dirs.length) {
  console.error("usage: bun bench/metal-baseline/merge.ts OUT.json RUN_DIR...");
  process.exit(2);
}
const cells = new Map<string, Row>();
const profiles: Row[] = [];
const key = (row: Row) => `${row.fixture}|${row.engine.split(" ")[0]}|${row.phase}`;
for (const dir of dirs) {
  const rows = JSON.parse(fs.readFileSync(path.join(dir, "baseline-mac.json"), "utf8")) as Row[];
  for (const row of rows) {
    row.fixture = renames.get(row.fixture) ?? row.fixture;
    if (row.phase.startsWith("profile")) profiles.push(row);
    else cells.set(key(row), row);
  }
}
const pct = (values: number[], p: number) => {
  if (!values.length) return null;
  const sorted = [...values].sort((a, b) => a - b);
  return Math.round(sorted[Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length))]! * 100) / 100;
};
const out: Row[] = [];
const order = ["open", "fling", "stream-30cps", "stream-firehose", "stream-reading"];
const fields = ["frames", "p50", "p95", "p99", "max", "over8ms", "over16ms", "blankFrames", "ttffMs", "memMB"];
const groups = new Map<string, Map<string, Row>>();
for (const row of cells.values()) {
  const group = `${row.fixture}|${row.engine.split(" ")[0]}`;
  const map = groups.get(group) ?? new Map<string, Row>();
  groups.set(group, map);
  map.set(row.phase, row);
}
for (const [group, map] of groups) {
  const [fixture, engineName] = group.split("|");
  const any = [...map.values()][0]!;
  for (const phase of order) {
    let row = map.get(phase);
    if (phase === "fling" && row && map.get("fling-down")) {
      const down = map.get("fling-down")!;
      // Frame intervals of both directions are in raw/; the joined percentiles come from them when present.
      row = { ...row, notes: `${row.notes} | then ${down.notes}`, flingDown: Object.fromEntries(fields.map((f) => [f, down[f] ?? null])) };
      const raws = dirs
        .map((dir) => path.join(dir, "raw", `${fixture}-${engineName}`))
        .filter((dir) => fs.existsSync(path.join(dir, "fling-up.json")) && fs.existsSync(path.join(dir, "fling-down.json")));
      const rawDir = raws.at(-1);
      if (rawDir) {
        const up = JSON.parse(fs.readFileSync(path.join(rawDir, "fling-up.json"), "utf8"));
        const dn = JSON.parse(fs.readFileSync(path.join(rawDir, "fling-down.json"), "utf8"));
        const intervals: number[] = [...up.intervals, ...dn.intervals];
        const missing: number[] = [...up.missing, ...dn.missing];
        Object.assign(row, {
          frames: intervals.length,
          p50: pct(intervals, 50),
          p95: pct(intervals, 95),
          p99: pct(intervals, 99),
          max: Math.round(Math.max(...intervals) * 100) / 100,
          over8ms: intervals.filter((ms) => ms > 1000 / 120 + 0.5).length,
          over16ms: intervals.filter((ms) => ms > 1000 / 60 + 0.5).length,
          blankFrames: missing.filter((px) => px > 0.5).length,
          flingUp: Object.fromEntries(fields.map((f) => [f, map.get("fling")![f] ?? null])),
        });
      }
    }
    if (phase === "stream-reading" && row && map.get("memory-after-stream"))
      row = { ...row, memMB: map.get("memory-after-stream")!.memMB, notes: `${row.notes}; memMB: ${map.get("memory-after-stream")!.notes}` };
    if (!row) {
      const error = map.get("error");
      row = {
        fixture: fixture!,
        engine: any.engine,
        phase,
        host: any.host,
        notes: error ? `not measured: ${error.notes}` : "not measured (see baseline-mac.md)",
      };
    }
    const cell: Row = { fixture: fixture!, phase, engine: row.engine, host: row.host };
    for (const f of fields) cell[f] = row[f] ?? null;
    // The reader's row drift while a stream lands above-or-below them (CSS px, which are points).
    const drift = /max drift (\d+(?:\.\d+)?) px/.exec(String(row.notes ?? ""));
    if (phase === "stream-reading" && drift) cell.anchorDriftPt = Number(drift[1]);
    for (const extra of ["catchUpMs", "flingUp", "flingDown", "scrollerReplaced"]) if (row[extra] !== undefined) cell[extra] = row[extra];
    cell.notes = row.notes ?? "";
    out.push(cell);
  }
}
const fixtureOrder = ["mixed-1k", "mixed-10k", "mixed-100k", "markdown-huge", "markdown-huge-10mb", "diff-huge", "code-huge"];
const rank = (f: string) => (fixtureOrder.indexOf(f) + 1 || 99) * 10;
out.sort(
  (a, b) =>
    rank(a.fixture) - rank(b.fixture) ||
    a.engine.localeCompare(b.engine) * -1 ||
    order.indexOf(a.phase) - order.indexOf(b.phase),
);
let written: Row[] = out;
if (primary) {
  const byCell = new Map<string, Row[]>();
  for (const row of out) byCell.set(`${row.fixture}|${row.phase}`, [...(byCell.get(`${row.fixture}|${row.phase}`) ?? []), row]);
  written = [...byCell.values()].map((rows) => {
    const main = rows.find((r) => r.engine.startsWith(primary)) ?? rows[0]!;
    const nested = Object.fromEntries(
      rows.filter((r) => r !== main).map((r) => {
        const { fixture: _f, phase: _p, ...rest } = r;
        return [r.engine.split(" ")[0], rest];
      }),
    );
    return { ...main, ...nested };
  });
}
fs.writeFileSync(outFile, `${JSON.stringify(written, null, 1)}\n`);
fs.writeFileSync(outFile.replace(/\.json$/, "") + ".profiles.json", `${JSON.stringify(profiles, null, 1)}\n`);
console.log(`${written.length} cells, ${profiles.length} profiles -> ${outFile}`);
