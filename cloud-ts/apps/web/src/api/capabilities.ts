import type { MachineSize } from "@cloud-ts/protocol";
import type { Capabilities } from "@cloud-ts/protocol/ext/capabilities";
import { type Choice, SIZE_CHOICES } from "../catalog.ts";
import { HOSTED } from "../mode.ts";
import { get, type Resource, useResource } from "./http.ts";

// What the server offers this person in one answer (GET /v1/capabilities, packages/protocol/src/ext/capabilities.ts):
// the plan, the sizes it allows, the agents with their pickers. Reading it starts nothing, unlike
// GET /v1/harnesses without a machine, which on the hosted backend readies a machine for a draft.

export type { Capabilities };

export const useCapabilities = (): Resource<Capabilities> => useResource(HOSTED ? "capabilities" : null, () => get<Capabilities>("/v1/capabilities"), 30_000);

/** The machine sizes to offer: the server's, with the ones the plan leaves out switched off. */
export function sizeChoices(c: Capabilities | undefined): Choice<MachineSize>[] {
  if (!c) return SIZE_CHOICES;
  return c.sizes.map((s) => ({
    value: s.id,
    label: s.id.toUpperCase() + (s.allowed ? "" : " (not in the plan)"),
    hint: `${s.vcpu} vCPU · ${s.memGiB} GB memory · ${s.diskGiB} GB disk`,
    off: !s.allowed,
  }));
}

/** The size a start asks for: the person's own when the plan allows it, else the server's. */
export function sizeFor(c: Capabilities | undefined, wanted: MachineSize): MachineSize {
  if (!c || c.sizes.some((s) => s.id === wanted && s.allowed)) return wanted;
  return c.sizes.some((s) => s.id === c.defaultSize && s.allowed) ? c.defaultSize : (c.largestSize ?? c.defaultSize);
}

/** Why a new machine would be refused now, as the server's own code, or nothing. */
export function startRefusal(c: Capabilities | undefined): string | undefined {
  if (!c) return undefined;
  if (!c.plan.cloud) return "cloud_plan_required";
  const m = c.plan.machines;
  return c.plan.enforced && m && m.held >= m.max ? "cloud_machine_limit" : undefined;
}
