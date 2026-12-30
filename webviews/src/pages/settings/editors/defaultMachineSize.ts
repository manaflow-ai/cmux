import type { CloudPlanLimits } from "../ops";

export const DEFAULT_MACHINE_SIZE_KEY = "cloud.defaultMachineSize";
export const DEFAULT_MACHINE_SIZE_AUTO = "auto";

export type CloudMachineSizeSpec = {
  readonly value: "auto" | "sm" | "md" | "lg" | "xl" | "2xl";
  readonly label: string;
  readonly cpu: number;
  readonly memoryMb: number;
  /** The smallest cmux NEXT plan that makes it. */
  readonly minPlan: "Plus" | "Pro" | "Max";
};

export const CLOUD_MACHINE_SIZE_SPECS: readonly CloudMachineSizeSpec[] = [
  { value: "auto", label: "Automatic (2 vCPU · 4 GB)", cpu: 2, memoryMb: 4096, minPlan: "Plus" },
  { value: "sm", label: "Small (2 vCPU · 4 GB)", cpu: 2, memoryMb: 4096, minPlan: "Plus" },
  { value: "md", label: "Medium (4 vCPU · 8 GB)", cpu: 4, memoryMb: 8192, minPlan: "Plus" },
  { value: "lg", label: "Large (8 vCPU · 16 GB)", cpu: 8, memoryMb: 16384, minPlan: "Pro" },
  { value: "xl", label: "XL (16 vCPU · 32 GB)", cpu: 16, memoryMb: 32768, minPlan: "Max" },
  { value: "2xl", label: "2XL (32 vCPU · 64 GB)", cpu: 32, memoryMb: 65536, minPlan: "Max" },
];

export type DefaultMachineSizeOption = {
  readonly value: string;
  readonly label: string;
  readonly locked: boolean;
  readonly requiresPlan?: "Plus" | "Pro" | "Max";
};

/** Max vCPUs implied by a known plan id when the host did not report `max_cpu` / `memory_options_mb`. */
function planMaxCpu(planId: string | null | undefined): number | null {
  switch (planId?.trim().toLowerCase()) {
    case "none":
    case "free":
      return 0;
    case "next_plus":
    case "go":
      return 4;
    case "next_pro":
    case "pro":
    case "team":
    case "founders":
      return 8;
    case "next_max":
    case "max":
    case "stub_default":
    case "company":
    case "company_max":
      return 32;
    default:
      return null;
  }
}

function isSizeLocked(spec: CloudMachineSizeSpec, plan: CloudPlanLimits | null): boolean {
  if (!plan || spec.value === DEFAULT_MACHINE_SIZE_AUTO) return false;
  const id = plan.plan_id?.trim().toLowerCase() ?? null;
  if (id === "none" || id === "free") return true;
  if (plan.locked_memory_options_mb?.includes(spec.memoryMb)) return true;
  const maxCpu = typeof plan.max_cpu === "number" ? plan.max_cpu : planMaxCpu(id);
  if (maxCpu !== null && spec.cpu > maxCpu) return true;
  if (plan.memory_options_mb && plan.memory_options_mb.length > 0) {
    let maxMem = plan.memory_options_mb[0]!;
    for (let i = 1; i < plan.memory_options_mb.length; i += 1) {
      if (plan.memory_options_mb[i]! > maxMem) maxMem = plan.memory_options_mb[i]!;
    }
    if (spec.memoryMb > maxMem) return true;
  }
  return false;
}

/**
 * The menu's items for Settings > Cloud > Default Machine Size:
 * - Always allows Automatic.
 * - Marks sizes above the user's current plan (Plus / Pro / Max) as locked with the plan needed.
 */
export function defaultMachineSizeOptions(
  value: unknown,
  plan: CloudPlanLimits | null,
): {
  selected: string;
  options: DefaultMachineSizeOption[];
  selectedLockedPlan?: "Plus" | "Pro" | "Max";
  /** No Cloud plan at all (`none` / `free`): Cloud itself is locked until cmux NEXT Plus. */
  cloudLocked: boolean;
} {
  const planId = plan?.plan_id?.trim().toLowerCase();
  const cloudLocked = planId === "none" || planId === "free";
  const raw = typeof value === "string" && value !== "" ? value : DEFAULT_MACHINE_SIZE_AUTO;
  let known = false;
  let matched: DefaultMachineSizeOption | undefined;
  let autoOption: DefaultMachineSizeOption | undefined;
  const options: DefaultMachineSizeOption[] = [];
  for (let i = 0; i < CLOUD_MACHINE_SIZE_SPECS.length; i += 1) {
    const spec = CLOUD_MACHINE_SIZE_SPECS[i]!;
    const locked = isSizeLocked(spec, plan);
    const option: DefaultMachineSizeOption = locked
      ? { value: spec.value, label: `${spec.label} — ${spec.minPlan}`, locked: true, requiresPlan: spec.minPlan }
      : { value: spec.value, label: spec.label, locked: false };
    options.push(option);
    if (spec.value === raw) {
      known = true;
      matched = option;
    }
    if (spec.value === DEFAULT_MACHINE_SIZE_AUTO) autoOption = option;
  }
  const selected = known ? raw : DEFAULT_MACHINE_SIZE_AUTO;
  const current = known ? matched : autoOption;
  return current?.locked && current.requiresPlan
    ? { selected, options, cloudLocked, selectedLockedPlan: current.requiresPlan }
    : { selected, options, cloudLocked };
}
