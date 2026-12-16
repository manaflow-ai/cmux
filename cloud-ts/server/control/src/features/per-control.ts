import type { Feature, FeatureCtx } from "./types.ts";

// `FEATURES` is one module-level array, and more than one control plane can run in a process
// (tests on Bun, one object per team on the edge). A feature written as a closure over its own
// state (`let ctx`, maps, timers) must therefore not be listed as a single object: every control
// plane would share the state of the one that ran `init` last, and answer one team with another
// team's data. `perControl(make)` lists such a feature safely: it holds nothing itself and gives
// each control plane (each `ctx`) its own instance from `make`.

const HOOKS = [
  "init",
  "routes",
  "authenticate",
  "admitMachine",
  "validateInferenceMode",
  "machineEnv",
  "placeThread",
  "beforeSessionStart",
  "sessionEnv",
  "onThreadCreated",
  "onThreadEvent",
  "onResume",
  "onResumeMarked",
  "onMachineExt",
  "onClientExt",
  "onMachineBin",
  "onClientBin",
  "onClientClose",
] as const;

export type PerControl<F extends Feature> = Feature & {
  /** The instance of one control plane (made on first use). */
  of(ctx: FeatureCtx): F;
};

export function perControl<F extends Feature>(make: () => F): PerControl<F> {
  const instances = new WeakMap<FeatureCtx, F>();
  const of = (ctx: FeatureCtx): F => {
    let f = instances.get(ctx);
    if (!f) instances.set(ctx, (f = make()));
    return f;
  };
  // Only the hooks the feature has are listed, so the core skips the rest as before.
  const shape = make();
  const out: Record<string, unknown> = { name: shape.name, of };
  if (shape.runtimes) out.runtimes = shape.runtimes;
  if (shape.binNs) out.binNs = shape.binNs;
  if (shape.stickyExt) out.stickyExt = shape.stickyExt;
  for (const h of HOOKS) {
    if (typeof shape[h] !== "function") continue;
    // Every hook takes its ctx last.
    out[h] = (...args: unknown[]) => {
      const f = of(args[args.length - 1] as FeatureCtx);
      return (f[h] as (...a: unknown[]) => unknown).apply(f, args);
    };
  }
  out.shutdown = (ctx: FeatureCtx) => {
    instances.get(ctx)?.shutdown?.(ctx);
    instances.delete(ctx);
  };
  return out as unknown as PerControl<F>;
}
