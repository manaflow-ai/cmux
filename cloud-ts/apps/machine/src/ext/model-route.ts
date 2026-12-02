import type { MachineEnvUpdate } from "../../../../packages/protocol/src/ext/model-route.ts";
import { MODEL_ROUTE_ENV_KEYS, MODEL_ROUTE_NS } from "../../../../packages/protocol/src/ext/model-route.ts";
import type { MachineExt } from "./types.ts";

/**
 * The machine side of the model route. The route's base URL and token arrive in the machine's
 * boot env, so harnesses inherit them. When the control plane rotates the token it sends the
 * new values here; they go into this process's env, which every harness started afterwards
 * inherits. Only the route's own names are accepted, and nothing is written to disk.
 */
export const modelRouteExt: MachineExt = {
  ns: MODEL_ROUTE_NS,
  handle(msg, api) {
    if (msg.type !== "env") throw new Error(`unknown ${MODEL_ROUTE_NS} message ${msg.type}`);
    const set = (msg.body as MachineEnvUpdate | undefined)?.set ?? {};
    const applied: string[] = [];
    for (const k of MODEL_ROUTE_ENV_KEYS) {
      const v = set[k];
      if (typeof v !== "string" || !v) continue;
      process.env[k] = v;
      applied.push(k);
    }
    if (msg.id) api.reply(msg, { applied });
  },
};
