import { expect, test, setDefaultTimeout } from "bun:test";
setDefaultTimeout(600_000);
test("measure: base render-counts bench, key scenario", () => {
  const r = Bun.spawnSync(["bun", "bench/render-counts.bench.ts", "300", "--only", "key", "--keys", "30", "--dev"], {
    cwd: new URL("..", import.meta.url).pathname,
    stdout: "pipe",
    stderr: "pipe",
  });
  console.log(r.stdout.toString());
  console.log(r.stderr.toString().slice(-3000));
  expect(r.exitCode).toBe(0);
});
