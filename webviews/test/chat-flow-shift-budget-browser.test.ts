import { expect, test, setDefaultTimeout } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
setDefaultTimeout(900_000);
test("measure: base render-counts bench, key scenario (dev React, counts only)", () => {
  const root = new URL("..", import.meta.url).pathname;
  const bench = `${root}bench/render-counts.bench.ts`;
  writeFileSync(bench, readFileSync(bench, "utf8").replace("{ dev: false }", "{ dev: true }"));
  const r = Bun.spawnSync(["bun", "bench/render-counts.bench.ts", "300", "--only", "key", "--keys", "30", "--dev"], {
    cwd: root, stdout: "pipe", stderr: "pipe",
  });
  console.log("RC-OUT " + r.stdout.toString());
  console.log("RC-ERR " + r.stderr.toString().slice(-3000));
  expect(r.exitCode).toBe(0);
});
