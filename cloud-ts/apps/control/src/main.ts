import { homedir } from "node:os";
import { join } from "node:path";
import { mkdirSync } from "node:fs";
import type { MachineSize } from "@cloud-ts/protocol";
import { Control } from "./control.ts";
import { Store } from "./db.ts";
import { LocalDriver } from "./drivers/local.ts";
import { serve } from "./server.ts";

export type StartOptions = {
  port?: number;
  dataDir?: string;
  pool?: Partial<Record<MachineSize, number>>;
  warmAgents?: string;
  idlePauseMs?: number;
  development?: boolean;
  apiToken?: string;
};

export function start(o: StartOptions = {}) {
  const dataDir = o.dataDir ?? process.env.CLOUD_TS_DATA ?? join(homedir(), ".cloud-ts");
  mkdirSync(dataDir, { recursive: true });
  const store = new Store(join(dataDir, "control.sqlite"));
  const driver = new LocalDriver(join(dataDir, "machines"));
  let url = "";
  const control = new Control({
    store,
    driver,
    controlUrl: () => url,
    pool: o.pool ?? parsePool(process.env.CLOUD_TS_POOL ?? "sm:1"),
    warmAgents: o.warmAgents ?? process.env.CLOUD_TS_WARM ?? "claude:1",
    idlePauseMs: o.idlePauseMs ?? Number(process.env.CLOUD_TS_IDLE_PAUSE_MS ?? 5 * 60_000),
  });
  const server = serve(control, {
    port: o.port ?? Number(process.env.PORT ?? 4780),
    development: o.development ?? process.env.NODE_ENV !== "production",
    apiToken: o.apiToken ?? process.env.CLOUD_TS_API_TOKEN,
  });
  url = `ws://127.0.0.1:${server.port}/v1/machine`;
  control.refillPool();
  const stop = () => {
    control.shutdown();
    driver.shutdown();
    server.stop(true);
  };
  return { control, server, driver, store, stop, url: `http://127.0.0.1:${server.port}` };
}

function parsePool(s: string): Partial<Record<MachineSize, number>> {
  const out: Partial<Record<MachineSize, number>> = {};
  for (const p of s.split(",").filter(Boolean)) {
    const [k, n] = p.split(":");
    out[k as MachineSize] = Number(n ?? 1);
  }
  return out;
}

if (import.meta.main) {
  const app = start();
  console.log(`cloud-ts control plane on ${app.url}`);
  for (const sig of ["SIGINT", "SIGTERM"] as const)
    process.on(sig, () => {
      app.stop();
      process.exit(0);
    });
}
