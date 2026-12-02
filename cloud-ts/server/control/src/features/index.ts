import { accounts } from "./accounts.ts";
import { github } from "./github.ts";
import { machinesLifecycleFeature } from "./machines-lifecycle.ts";
import { mcp } from "./mcp.ts";
import type { Feature } from "./types.ts";

// One import and one entry per feature. Keep sorted by name; merges stay one-line.
export const FEATURES: Feature[] = [
  accounts,
  github,
  machinesLifecycleFeature,
  mcp,
];
