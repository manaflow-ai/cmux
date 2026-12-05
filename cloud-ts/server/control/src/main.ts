import { homedir } from "node:os";
import { KEK_ENV, localKeyring } from "./features/env-sealing.ts";
import { join } from "node:path";
import { mkdirSync, readFileSync, statSync } from "node:fs";
import type { MachineSize } from "@cloud-ts/protocol";
import { parsePool } from "./config.ts";
import { Control } from "./control.ts";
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
  const given = o.env ?? process.env;
  const dataDir = o.dataDir ?? given.CLOUD_TS_DATA ?? join(homedir(), ".cloud-ts");
  mkdirSync(dataDir, { recursive: true });
  // Environment values are sealed under CLOUD_TS_ENV_KEK (features/env-sealing.ts). With none set, this
  // computer's control plane uses a keyring kept beside its database. It is added to a view of the
  // environment, never to the process's own, so no machine or harness this process starts inherits it;
  // the view reads everything else from `given` live (CLOUD_TS_PUBLIC_WS changes while running).
  const env: Record<string, string | undefined> = given[KEK_ENV] ? given : Object.assign(Object.create(given), { [KEK_ENV]: localKeyring(dataDir) });
  const sql = new BunSql(join(dataDir, "control.sqlite"));
  const store = new Store(sql);
  const driver = o.driver ? o.driver(dataDir) : driverFromEnv(given, dataDir);
  let url = "";
  const control = new Control({
    store,
    driver,
    controlUrl: () => publicWsFromFile(given) ?? url,
    pool: o.pool ?? parsePool(env.CLOUD_TS_POOL ?? "sm:1"),
    warmAgents: o.warmAgents ?? env.CLOUD_TS_WARM ?? "claude:1",
    idlePauseMs: o.idlePauseMs ?? Number(env.CLOUD_TS_IDLE_PAUSE_MS ?? 5 * 60_000),
    features: o.features ?? FEATURES,
    env,
    linkWaitMs: o.linkWaitMs,
    linkPingMs: Number(env.CLOUD_TS_LINK_PING_MS ?? 15_000),
    log: o.log,
  });
  await control.init();
  const server = serve(control, {
    port: o.port ?? Number(env.PORT ?? 4780),
    development: o.development ?? env.NODE_ENV !== "production",
    apiToken: o.apiToken ?? env.CLOUD_TS_API_TOKEN,
  });
  url = publicWsFromFile(given) ?? given.CLOUD_TS_PUBLIC_WS ?? `ws://127.0.0.1:${server.port}/v1/machine`;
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
