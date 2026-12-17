import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";

// Run the actual report CLI with disposable recorded results, no browser.
test("perf report exposes recorded tails, sample counts and tokenizer provenance", (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "cmux-perf-report-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  fs.copyFileSync(new URL("../perf/report.mjs", import.meta.url), path.join(dir, "report.mjs"));
  fs.mkdirSync(path.join(dir, "results"));
  const save = (name, data) => fs.writeFileSync(path.join(dir, "results", `${name}.json`), JSON.stringify(data));
  save("before-cmux-dev", { backend: "cmux-dev", runs: 3, tokenizer: "o200k_base (js-tiktoken)", pages: {
    form: { p50: 12, p95: 30, firstMs: 30, runs: [{ snapMs: 30 }, { snapMs: 12 }, { snapMs: 10 }], printedTokens: 42, treeTokens: 100 },
    blank: { p50: 0, p95: 0, runs: [{ snapMs: 0 }], printedTokens: 0, treeTokens: 0 },
    failed: { error: "fixture failed" },
  } });
  save("after-cmux", { backend: "cmux", runs: 9, tokenizer: "bytes/4 (js-tiktoken not installed)", pages: {
    form: { tools: { cmux: { p50: 7, p95: 19, firstMs: 19, runs: [{ snapMs: 19 }, { snapMs: 7 }], printedTokens: 35, treeTokens: 80 } } },
    blank: {},
  } });
  save("old-cmux", { backend: "cmux", pages: { form: { p50: 11, p95: 25, printedTokens: 99, treeTokens: 200 } } });
  const out = execFileSync(process.execPath, [path.join(dir, "report.mjs"), "before-cmux-dev", "after-cmux", "old-cmux"], { encoding: "utf8" });
  const section = (title) => {
    const match = out.split("### ").find((s) => s.startsWith(title + "\n"));
    assert.ok(match, `missing section: ${title}`);
    return match;
  };
  assert.doesNotMatch(out, /p50 of 5/);
  assert.match(section("Snapshot time, p95 (ms)"), /\| form \| 30 \| 19 \| 25 \|/);
  assert.match(section("Snapshot samples (recorded)"), /\| form \| 3 \| 2 \|  \|/);
  const printed = section("Printed tokens (first snapshot)");
  assert.match(printed, /cmux dev before \(o200k_base \(js-tiktoken\)\)/);
  assert.match(printed, /cmux app after \(bytes\/4 \(js-tiktoken not installed\)\)/);
  assert.match(printed, /cmux app old \(unknown tokenizer\)/);
  assert.match(printed, /\| form \| 42 \| 35 \| 99 \|/);
  assert.match(printed, /\| blank \| 0 \|  \|  \|/);
  assert.match(printed, /\| failed \| error \|  \|  \|/);
  assert.match(section("Full tree tokens (first snapshot)"), /\| form \| 100 \| 80 \| 200 \|/);
});
