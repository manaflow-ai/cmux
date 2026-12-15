// One repeatable entry point for the webviews hot paths named in Leo's performance ask.
// Run from webviews with `bun bench/fast-hotpaths-standalone.bench.ts`; the in-process suite is
// bench/fast-hotpaths.bench.ts.
/// <reference types="bun" />

const benches = [
  ["bench/session-store-change.bench.ts", "3000", "200"],
  ["bench/search-engine.bench.ts"],
  ["bench/model-picker-search.bench.ts"],
  ["bench/webview-caches-worst-case.bench.ts"],
  ["bench/artifacts-line-diff.bench.ts"],
] as const;

let failed = false;
for (const args of benches) {
  console.log(`\nFAST-HOTPATHS ${args[0]}`);
  const result = Bun.spawnSync({ cmd: [process.execPath, ...args], stdout: "pipe", stderr: "pipe" });
  process.stdout.write(result.stdout);
  process.stderr.write(result.stderr);
  if (result.exitCode !== 0) failed = true;
}
process.exit(failed ? 1 : 0);
