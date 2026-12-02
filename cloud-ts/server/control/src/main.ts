import { homedir } from "node:os";
import { join } from "node:path";
import { mkdirSync } from "node:fs";
import type { MachineSize } from "@cloud-ts/protocol";
import { Control } from "./control.ts";
import { Store } from "./db.ts";
import { driverFromEnv } from "./drivers/index.ts";
import type { MachineDriver } from "./drivers/types.ts";
import { FEATURES } from "./features/index.ts";
import type { Feature } from "./features/types.ts";
import { serve } from "./server.ts";
import { BunSql } from "./sql.ts";

export type StartOptions = {
  port?: number;
  dataDir?: string;
  pool?: Partial<Record<MachineSize, number>>;
  warmAgents?: string;
  idlePauseMs?: number;
  development?: boolean;
  apiToken?: string;
  /** Default: the driver the environment asks for (drivers/index.ts); with nothing set, the local driver under dataDir/machines. */
  driver?: (dataDir: string) => MachineDriver;
  /** Default: FEATURES from features/index.ts. */
  features?: Feature[];
  env?: Record<string, string | undefined>;
};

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
    controlUrl: () => url,
    pool: o.pool ?? parsePool(env.CLOUD_TS_POOL ?? "sm:1"),
    warmAgents: o.warmAgents ?? env.CLOUD_TS_WARM ?? "claude:1",
    idlePauseMs: o.idlePauseMs ?? Number(env.CLOUD_TS_IDLE_PAUSE_MS ?? 5 * 60_000),
    features: o.features ?? FEATURES,
    env,
  });
  await control.init();
  const server = serve(control, {
    port: o.port ?? Number(env.PORT ?? 4780),
    development: o.development ?? env.NODE_ENV !== "production",
    apiToken: o.apiToken ?? env.CLOUD_TS_API_TOKEN,
  });
  url = env.CLOUD_TS_PUBLIC_WS ?? `ws://127.0.0.1:${server.port}/v1/machine`;
  control.refillPool();
  const stop = () => {
    control.shutdown();
    driver.shutdown?.();
    server.stop(true);
  };
  return { control, server, driver, store, sql, stop, url: `http://127.0.0.1:${server.port}` };
}

export function parsePool(s: string): Partial<Record<MachineSize, number>> {
  const out: Partial<Record<MachineSize, number>> = {};
  for (const p of s.split(",").filter(Boolean)) {
    const [k, n] = p.split(":");
    out[k as MachineSize] = Number(n ?? 1);
  }
  return out;
}

if (import.meta.main) {
  const app = await start();
  console.log(`cloud-ts control plane on ${app.url}`);
  for (const sig of ["SIGINT", "SIGTERM"] as const)
    process.on(sig, () => {
      app.stop();
      process.exit(0);
    });
}
