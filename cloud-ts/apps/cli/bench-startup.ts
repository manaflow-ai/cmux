import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// CLI cold start: ms from spawning `cloud-ts machine ls --json` to its first request reaching
// the server, and to the process ending. Run: bun apps/cli/bench-startup.ts [-n 30]
// The server here is a stub that answers at once, so the numbers are the CLI's own.

const n = Number(process.argv[process.argv.indexOf("-n") + 1] || 30);
const dir = mkdtempSync(join(tmpdir(), "cloud-ts-cli-bench-"));
const bin = join(dir, "cloud-ts");
const main = join(import.meta.dir, "src/main.ts");

const build = Bun.spawnSync(["bun", "build", "--compile", "--minify", main, "--outfile", bin], { env: { ...process.env, BUN_OPTIONS: "" }, stderr: "pipe" });
if (build.exitCode !== 0) throw new Error(build.stderr.toString());

let arrived = 0;
const server = Bun.serve({
  port: 0,
  hostname: "127.0.0.1",
  fetch() {
    arrived = performance.now();
    return Response.json({ machines: [] });
  },
});

async function measure(cmd: string[]) {
  const first: number[] = [];
  const total: number[] = [];
  for (let i = 0; i < n + 3; i++) {
    arrived = 0;
    const t0 = performance.now();
    const p = Bun.spawn([...cmd, "machine", "ls", "--json"], {
      env: { ...process.env, BUN_OPTIONS: "", CLOUD_TS_URL: `http://127.0.0.1:${server.port}`, CLOUD_TS_CONFIG_DIR: dir },
      stdout: "ignore",
      stderr: "inherit",
    });
    const code = await p.exited;
    const t1 = performance.now();
    if (code !== 0 || !arrived) throw new Error(`run failed (exit ${code})`);
    if (i < 3) continue; // warm the file cache
    first.push(arrived - t0);
    total.push(t1 - t0);
  }
  const q = (a: number[], p: number) => [...a].sort((x, y) => x - y)[Math.min(a.length - 1, Math.floor(a.length * p))]!.toFixed(1);
  return { first_request_p50: q(first, 0.5), first_request_p95: q(first, 0.95), exit_p50: q(total, 0.5), exit_p95: q(total, 0.95) };
}

console.table({ compiled: await measure([bin]), "bun src/main.ts": await measure(["bun", main]) });
server.stop(true);
