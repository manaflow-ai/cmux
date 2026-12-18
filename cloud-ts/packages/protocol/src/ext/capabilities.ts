import type { ForkMode, HarnessInfo, MachineSize, RuntimeKind } from "../index.ts";
import type { InferenceStatus } from "./model-route.ts";

// Capabilities: what this backend offers the person asking, in one answer (`GET /v1/capabilities`).
// A client draws its pickers, limits and refusals from it instead of carrying a table of its own,
// so a change on the server needs no client update. HTTP body only.

export type CapabilitySize = {
  id: MachineSize;
  vcpu: number;
  memGiB: number;
  diskGiB: number;
  /** Whether the acting team's plan includes this size now. */
  allowed: boolean;
};

export type Capabilities = {
  surface: string;
  teamId: string | null;
  /** `cloud`: the plan has Cloud machines. `enforced` false: this server gates nothing by plan. */
  plan: {
    cloud: boolean;
    enforced: boolean;
    planId?: string;
    upgrade: string | null;
    /** The plan's machine cap and the machines held against it now (paused ones count). Null or absent: no cap known. */
    machines?: { max: number; held: number } | null;
  };
  sizes: CapabilitySize[];
  /** The size a start gets when it names none. */
  defaultSize: MachineSize;
  /** The largest size the plan allows, or null when it allows none. */
  largestSize: MachineSize | null;
  /** Every agent with its models, efforts and modes (as `GET /v1/harnesses`). */
  harnesses: HarnessInfo[];
  /** Byte limits: a folder brought by a start, a moved chat's copy, one exec's output. */
  caps: { folderBytes: number; moveBytes: number; execOutputBytes?: number };
  /** What is on: a feature's name, and `true` or where it comes from on this deployment. */
  features: Record<string, boolean | string | string[]>;
  /** Every `code` a refusal of this backend may carry. */
  refusalCodes: string[];
  /**
   * Included models and their data tiers for this person, where the model route serves them (as
   * `GET /v1/model-route/inference`): which tier a call uses now, the quotas of both, the providers of the retained one.
   */
  inference?: InferenceStatus;
  /** The machine agent this backend installs, where it serves one. */
  agent?: { sha256: string; path: string };
  /** Thread runtimes advertised by this backend (absent: machine only). */
  runtimes?: RuntimeCapabilities;
};

export type WorkspaceRuntimeCapability = {
  enabled: boolean;
  /** Fork modes accepted for workspace-bound threads (e.g. `["isolated"]`). */
  forkModes: ForkMode[];
  /** Harnesses available directly on the workspace runtime, when advertised separately from machines. */
  harnesses?: HarnessInfo[];
};

export type RuntimeCapabilities = {
  /** Default runtime selected when thread creation omits `runtime`. */
  default: RuntimeKind;
  machine: { enabled: boolean };
  workspace: WorkspaceRuntimeCapability;
};
