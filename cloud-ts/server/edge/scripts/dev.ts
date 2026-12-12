import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { buildWeb, EDGE_DIR, WEB_ENTRY, WEB_OUT } from "./build-web.ts";
import { startEdge } from "./stack.ts";

// `bun run dev` in server/edge: the control plane on the local edge simulator, with reload.
// - a change under server/ rebuilds and reloads the Worker (objects keep their SQLite);
// - a change under apps/web rebuilds the static assets (refresh the page);
// - machines are local processes, started by the driver host in this process.

const port = Number(process.env.PORT ?? 4781);
const dataDir = process.env.CLOUD_TS_EDGE_DATA ?? join(homedir(), ".cloud-ts-edge");

await buildWeb({ minify: false });
const web = Bun.spawn(["bun", "build", WEB_ENTRY, "--outdir", WEB_OUT, "--public-path", "/", "--watch", "--no-clear-screen"], {
  cwd: dirname(EDGE_DIR),
  env: { ...process.env, BUN_OPTIONS: "" },
  stdout: "ignore",
  stderr: "inherit",
});

const pass = ["CLOUD_TS_API_TOKEN", "CLOUD_TS_WARM", "CLOUD_TS_IDLE_PAUSE_MS", "CLOUD_TS_TEAM"] as const;
const vars: Record<string, string> = { CLOUD_TS_POOL: process.env.CLOUD_TS_POOL ?? "sm:1", CLOUD_TS_DEV_TEAMS: "1" };
for (const k of pass) if (process.env[k] !== undefined) vars[k] = process.env[k]!;

const stack = await startEdge({ port, dataDir, vars, watch: true, webBuilt: true });
console.log(`cloud-ts control plane (edge simulator) on ${stack.url}`);

for (const sig of ["SIGINT", "SIGTERM"] as const)
  process.on(sig, async () => {
    web.kill();
    await stack.stop();
    process.exit(0);
  });
