// The machine controls the app offers for a chat's Cloud machine (`pane.tabState`'s `place.machine`):
// the sizes it can resize to, whether it resizes while running, and the toggles it can change now.
// The app writes it from Rust (cmux-cloud-handlers `RESIZE_SIZES` and the plan's limits); the page
// only parses it. Kept apart from placeModel.ts, which reads it, so neither imports the other's
// values at load.

/// One size of the app's resize offer (`place.machine.sizes`, Rust `cloud resize-machine`'s sizes).
export type MachineSize = {
  readonly id: "small" | "medium" | "large" | "xlarge";
  readonly vcpu: number;
  readonly memoryGib: number;
  /// The machine's size now.
  readonly current?: boolean;
  /// Why it cannot be picked now: Cloud only grows a machine (`shrink`), or the plan stops below it (`plan`).
  readonly why?: "shrink" | "plan";
  /// The plan that offers a size the person's plan does not (`why: "plan"`).
  readonly plan?: string;
};

/// The machine controls the app offers for the chat's Cloud machine (`place.machine`). Absent from an
/// app that offers none: the chip then draws only where the chat runs and its moves.
export type MachineOffer = {
  readonly sizes?: readonly MachineSize[];
  /// Cloud resizes the machine while it runs (grow only); a paused one wakes first.
  readonly resizeLive?: boolean;
  /// The toggles the app can change now; each draws only when it is listed.
  readonly toggles?: readonly MachineToggle[];
  /// The agent stays on its home machine while the work runs on this one: only when the app has it.
  readonly resident?: boolean;
};

export type MachineToggle = "autoSize" | "autoPause" | "resident";

const SIZE_IDS = ["small", "medium", "large", "xlarge"] as const;
const TOGGLES: readonly MachineToggle[] = ["autoSize", "autoPause", "resident"];

/// `place.machine` as the app sends it (camelCase), or none when it is not one.
export function machineOfferOf(value: unknown): MachineOffer | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const raw = value as Record<string, unknown>;
  const sizes = Array.isArray(raw.sizes)
    ? raw.sizes.flatMap((entry: unknown): MachineSize[] => {
        const size = (entry ?? {}) as Record<string, unknown>;
        if (!(SIZE_IDS as readonly unknown[]).includes(size.id)) return [];
        if (typeof size.vcpu !== "number" || typeof size.memoryGib !== "number") return [];
        return [
          {
            id: size.id as MachineSize["id"],
            vcpu: size.vcpu,
            memoryGib: size.memoryGib,
            ...(size.current === true ? { current: true } : {}),
            ...(size.why === "shrink" || size.why === "plan" ? { why: size.why } : {}),
            ...(typeof size.plan === "string" && size.plan ? { plan: size.plan } : {}),
          },
        ];
      })
    : undefined;
  const toggles = Array.isArray(raw.toggles)
    ? TOGGLES.filter((toggle) => (raw.toggles as readonly unknown[]).includes(toggle))
    : undefined;
  return {
    ...(sizes && sizes.length > 0 ? { sizes } : {}),
    ...(raw.resizeLive === true ? { resizeLive: true } : {}),
    ...(toggles && toggles.length > 0 ? { toggles } : {}),
    ...(typeof raw.resident === "boolean" ? { resident: raw.resident } : {}),
  };
}
