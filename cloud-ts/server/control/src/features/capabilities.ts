import { SIZES, type MachineSize, type Principal } from "@cloud-ts/protocol";
import type { Capabilities } from "@cloud-ts/protocol/ext/capabilities";
import { FOLDER_MAX_BYTES } from "@cloud-ts/protocol/ext/folder";
import { MOVE_MAX_BYTES } from "@cloud-ts/protocol/ext/move";
import { INFERENCE_REFUSAL_CODES, type InferenceStatus } from "@cloud-ts/protocol/ext/model-route";
import { PLAN_REFUSAL_CODES, type PlanResponse } from "@cloud-ts/protocol/ext/plan";
import { cloudV3RuntimeCapability } from "./cloud-v3.ts";
import type { Feature, FeatureCtx } from "./types.ts";

// Capabilities: one answer with everything a client would otherwise keep a table of.
//
//   GET /v1/capabilities   sizes and which the plan allows, the default size, agents with their models and modes,
//                          byte limits, what is on, and every refusal code
//
// The plan comes from this control plane's own plans feature (features/plans.ts) where it runs. A host that gates
// by another plan, or gets a feature from somewhere else, passes `extend` and changes the answer before it is sent.

export type CapabilitiesOpts = {
  /** The host's own view: returns the answer to send (the one given, changed). */
  extend?: (base: Capabilities, principal: Principal | null, ctx: FeatureCtx) => Capabilities | Promise<Capabilities>;
};

/** The size a thread gets when its start names none (control.ts `place`). */
export const DEFAULT_SIZE: MachineSize = "sm";

export function capabilitiesFeature(o: CapabilitiesOpts = {}): Feature {
  return {
    name: "capabilities",
    routes(ctx) {
      return {
        "GET /v1/capabilities": async (req, rc) => {
          const names = Object.keys(SIZES) as MachineSize[];
          // The plan as this control plane's own plans feature says it, where that feature runs.
          let plan: PlanResponse | null = null;
          const read = ctx.control.features.find((f) => f.name === "plans")?.routes?.(ctx)["GET /v1/plan"];
          try {
            const r = typeof read === "function" ? await read(req, rc) : null;
            if (r?.ok) plan = (await r.json()) as PlanResponse;
          } catch {}
          const enforced = !!plan?.enforced;
          const allowed = (s: MachineSize) => !enforced || !!plan?.limits?.sizes.includes(s);
          // Included models and their data tiers, as the model route says them, where it runs.
          let inference: InferenceStatus | null = null;
          const tiers = ctx.control.features.find((f) => f.name === "model-route")?.routes?.(ctx)["GET /v1/model-route/inference"];
          try {
            const r = typeof tiers === "function" ? await tiers(req, rc) : null;
            const said = r?.ok ? ((await r.json()) as InferenceStatus) : null;
            // A control plane with no included upstream says nothing of it.
            if (said && !(said.state === "unavailable" && said.reason === "not_configured")) inference = said;
          } catch {}
          const base: Capabilities = {
            surface: "cloud-ts",
            teamId: rc.principal?.teamId ?? null,
            plan: { cloud: !enforced || !!plan?.limits, enforced, ...(plan ? { planId: plan.planId } : {}), upgrade: enforced ? (plan?.upgradePlan ?? null) : null },
            sizes: names.map((id) => ({ id, ...SIZES[id], allowed: allowed(id) })),
            defaultSize: DEFAULT_SIZE,
            largestSize: names.filter(allowed).at(-1) ?? null,
            harnesses: ctx.control.harnesses(undefined, rc.principal),
            caps: { folderBytes: FOLDER_MAX_BYTES, moveBytes: MOVE_MAX_BYTES },
            // `folderLink`: a folder of the person's computer is linked (read from there, live), not copied, by default.
            features: {
              ...Object.fromEntries(
                ctx.control.features
                  .filter((f) => f.name !== "cloud-v3" || cloudV3RuntimeCapability(ctx).enabled)
                  .map((f) => [f.name, true]),
              ),
              folderLink: ctx.control.linksFolders(),
              netEgress: true,
            },
            refusalCodes: [...PLAN_REFUSAL_CODES, ...(inference ? INFERENCE_REFUSAL_CODES : [])],
            ...(inference ? { inference } : {}),
            runtimes: {
              default: "machine",
              machine: { enabled: true },
              workspace: cloudV3RuntimeCapability(ctx),
            },
          };
          return Response.json(o.extend ? await o.extend(base, rc.principal, ctx) : base);
        },
      };
    },
  };
}

export const capabilities = capabilitiesFeature();
