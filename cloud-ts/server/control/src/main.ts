import { homedir } from "node:os";
import { join } from "node:path";
import { mkdirSync, readFileSync, statSync } from "node:fs";
import type { MachineSize } from "@cloud-ts/protocol";
import { parsePool } from "./config.ts";
import { Control, type ControlOpts } from "./control.ts";
import { Store } from "./db.ts";
import { driverFromEnv } from "./drivers/index.ts";
import type { MachineDriver } from "./drivers/types.ts";
import { FEATURES } from "./features/index.ts";
import type { Feature } from "./features/types.ts";
import { serve } from "./server.ts";
import { BunSql } from "./sql.ts";

export { parsePool };

export type StartOptions = {
  port?: number;
  dataDir?: string;
  pool?: Partial<Record<MachineSize, number>>;
  warmAgents?: string;
  idlePauseMs?: number;
  /** How long a request for a thread waits for its machine to dial in (Control `linkWaitMs`). */
  linkWaitMs?: number;
  /** How long a wake may go without an answer (Control `wakeLimitMs`). */
  wakeLimitMs?: number;
  /** The agent the driver installs at every wake (Control `agentBuild`). */
  agentBuild?: string;
  agentBeside?: boolean;
  onAgent?: ControlOpts["onAgent"];
  /** ControlOpts `olderClock` (the tests'). */
  olderClock?: ControlOpts["olderClock"];
  /** How long a spare is held for a chat about to move here (Control `spareHoldMs`). */
  spareHoldMs?: number;
  /** The clock a spare's silence is measured on (Control `spareClock`). */
  spareClock?: ControlOpts["spareClock"];
  development?: boolean;
  apiToken?: string;
  /** Default: the driver the environment asks for (drivers/index.ts); with nothing set, the local driver under dataDir/machines. */
  driver?: (dataDir: string) => MachineDriver;
  /** Default: FEATURES from features/index.ts. */
  features?: Feature[];
  env?: Record<string, string | undefined>;
  /** Machine lifecycle lines (links up and down, failed creates). The process entry prints them. */
  log?: (line: string) => void;
};

let wsFile = { mtime: 0, url: "" };
/**
 * CLOUD_TS_PUBLIC_WS_FILE: a file holding the address machines dial, for a plane behind a relay
 * whose name can change while the plane runs (server/e2e/vm-plane.ts writes it). A new address
 * also becomes CLOUD_TS_PUBLIC_WS, which the model route builds its base URL from.
 */
function publicWsFromFile(env: Record<string, string | undefined>): string | undefined {
  const f = env.CLOUD_TS_PUBLIC_WS_FILE;
  if (!f) return undefined;
  try {
    const m = statSync(f).mtimeMs;
    if (m !== wsFile.mtime) {
      const url = readFileSync(f, "utf8").trim();
      if (url) wsFile = { mtime: m, url };
      env.CLOUD_TS_PUBLIC_WS = wsFile.url;
    }
  } catch {
    // no file yet: the last address read, or the env's
  }
  return wsFile.url || undefined;
}

/** Starts the control plane on Bun: store, driver, features, HTTP/WS server, warm pool. */
export async function start(o: StartOptions = {}) {
  const env = o.env ?? process.env;
  const dataDir = o.dataDir ?? env.CLOUD_TS_DATA ?? join(homedir(), ".cloud-ts");
  mkdirSync(dataDir, { recursive: true });
  const sql = new BunSql(join(dataDir, "control.sqlite"));
  const store = new Store(sql);
  const driver = o.driver ? o.driver(dataDir) : driverFromEnv(env, dataDir);
  let url = "";
  const control = new Control({
    store,
    driver,
    controlUrl: () => publicWsFromFile(env) ?? url,
    pool: o.pool ?? parsePool(env.CLOUD_TS_POOL ?? "sm:1"),
    warmAgents: o.warmAgents ?? env.CLOUD_TS_WARM ?? "claude:1",
    idlePauseMs: o.idlePauseMs ?? Number(env.CLOUD_TS_IDLE_PAUSE_MS ?? 5 * 60_000),
    features: o.features ?? FEATURES,
    env,
    linkWaitMs: o.linkWaitMs,
    wakeLimitMs: o.wakeLimitMs,
    agentBuild: o.agentBuild,
    agentBeside: o.agentBeside,
    onAgent: o.onAgent,
    olderClock: o.olderClock,
    spareHoldMs: o.spareHoldMs,
    spareClock: o.spareClock,
    linkPingMs: Number(env.CLOUD_TS_LINK_PING_MS ?? 15_000),
    ...(env.CLOUD_TS_LINK_QUIET_MS ? { linkQuietMs: Number(env.CLOUD_TS_LINK_QUIET_MS) } : {}),
    ...(env.CLOUD_TS_LINK_PROBE_MS ? { linkProbeMs: Number(env.CLOUD_TS_LINK_PROBE_MS) } : {}),
    ...(env.CLOUD_TS_TERM_HOLD_MS ? { termHoldMs: Number(env.CLOUD_TS_TERM_HOLD_MS) } : {}),
    ...(env.CLOUD_TS_TERM_QUEUE_BYTES ? { termQueueBytes: Number(env.CLOUD_TS_TERM_QUEUE_BYTES) } : {}),
    log: o.log,
  });
  await control.init();
  const server = serve(control, {
    port: o.port ?? Number(env.PORT ?? 4780),
    development: o.development ?? env.NODE_ENV !== "production",
    apiToken: o.apiToken ?? env.CLOUD_TS_API_TOKEN,
  });
  url = publicWsFromFile(env) ?? env.CLOUD_TS_PUBLIC_WS ?? `ws://127.0.0.1:${server.port}/v1/machine`;
  control.refillPool();
  const stop = () => {
    control.shutdown();
    driver.shutdown?.();
    server.stop(true);
  };
  return { control, server, driver, store, sql, stop, url: `http://127.0.0.1:${server.port}` };
}

if (import.meta.main) {
  const app = await start({ log: (line) => console.log(`${new Date().toISOString()} ${line}`) });
  console.log(`cloud-ts control plane on ${app.url}`);
  for (const sig of ["SIGINT", "SIGTERM"] as const)
    process.on(sig, () => {
      app.stop();
      process.exit(0);
    });
}
