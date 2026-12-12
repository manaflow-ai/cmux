import type { MachineDirectClear, MachineDirectLogin, MachineEnvUpdate } from "@cloud-ts/protocol/ext/model-route";
import { MODEL_ROUTE_ENV_KEYS, MODEL_ROUTE_NS } from "@cloud-ts/protocol/ext/model-route";
import { modelDirect } from "../model-direct.ts";
import { modelProxy } from "../model-proxy.ts";
import type { MachineExt } from "./types.ts";

/**
 * The machine side of the model route. The route's base URL and token arrive in the machine's
 * boot env, so harnesses inherit them. When the control plane rotates the token it sends the
 * new values here; they go into this process's env, which every harness started afterwards
 * inherits. Only the route's own names are accepted, and nothing is written to disk.
 */
export const modelRouteExt: MachineExt = {
  ns: MODEL_ROUTE_NS,
  init(api) {
    modelDirect.onNeeded = (body) => api.send({ op: "ext", ns: MODEL_ROUTE_NS, type: "direct.needed", body });
  },
  // A session whose calls go from this machine itself is pointed at this process's relay (model-direct.ts).
  beforeSessionStart(opts) {
    const env = modelDirect.env(opts.env);
    return env === opts.env ? undefined : { env };
  },
  shutdown: () => modelDirect.stop(),
  handle(msg, api) {
    // A login for one thread's direct calls: memory only, and nothing of it is answered or logged.
    if (msg.type === "direct") return modelDirect.set((msg.body ?? {}) as MachineDirectLogin);
    if (msg.type === "direct.clear") return modelDirect.clear(String((msg.body as MachineDirectClear | undefined)?.threadId));
    if (msg.type !== "env") throw new Error(`unknown ${MODEL_ROUTE_NS} message ${msg.type}`);
    const set = (msg.body as MachineEnvUpdate | undefined)?.set ?? {};
    const applied: string[] = [];
    for (const k of MODEL_ROUTE_ENV_KEYS) {
      const v = set[k];
      if (typeof v !== "string" || !v) continue;
      // With the loopback relay, running harnesses get the new token too; without it, only later ones.
      if (!modelProxy()?.take(k, v)) process.env[k] = v;
      applied.push(k);
    }
    if (msg.id) api.reply(msg, { applied });
  },
};
