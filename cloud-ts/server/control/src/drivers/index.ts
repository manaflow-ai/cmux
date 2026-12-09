import { join } from "node:path";
import type { MachineSize } from "@cloud-ts/protocol";
import { apiKeyFromEnv, FreestyleDriver } from "./freestyle.ts";
import { LocalDriver } from "./local.ts";
import type { MachineDriver } from "./types.ts";

/**
 * The driver the environment asks for. `CLOUD_TS_DRIVER=freestyle` runs machines as provider
 * VMs: `CLOUD_TS_VM_IMAGE` is the image snapshot id (server/image/build.ts prints it), or a
 * JSON object of size to id; the key comes from FREESTYLE_API_KEY or FREESTYLE_ENV_FILE;
 * `CLOUD_TS_VM_TTL` (seconds) gives every VM a deletion deadline, for tests. Machines must be
 * able to reach the control plane, so set CLOUD_TS_PUBLIC_WS too: a public address, or a private
 * one with CLOUD_TS_VM_VPC (a private network every VM joins) and CLOUD_TS_VM_TUNNEL (the tunnel id
 * whose far side, the plane's computer, the VMs may reach). Anything else: local processes.
 */
export function driverFromEnv(env: Record<string, string | undefined>, dataDir: string): MachineDriver {
  if (env.CLOUD_TS_DRIVER !== "freestyle") return new LocalDriver(join(dataDir, "machines"));
  const raw = env.CLOUD_TS_VM_IMAGE;
  if (!raw) throw new Error("CLOUD_TS_DRIVER=freestyle needs CLOUD_TS_VM_IMAGE");
  const image = raw.trim().startsWith("{") ? (JSON.parse(raw) as Partial<Record<MachineSize, string>>) : raw;
  const ttl = Number(env.CLOUD_TS_VM_TTL ?? 0);
  return new FreestyleDriver({
    api: { apiKey: apiKeyFromEnv(env) },
    image,
    ...(env.CLOUD_TS_VM_SLUG_PREFIX ? { slugPrefix: env.CLOUD_TS_VM_SLUG_PREFIX } : {}),
    ...(ttl > 0 ? { ttlSeconds: ttl, snapshotTtlSeconds: ttl } : {}),
    ...(env.CLOUD_TS_VM_VPC && env.CLOUD_TS_VM_TUNNEL ? { network: { vpc: env.CLOUD_TS_VM_VPC, tunnelId: env.CLOUD_TS_VM_TUNNEL } } : {}),
  });
}
