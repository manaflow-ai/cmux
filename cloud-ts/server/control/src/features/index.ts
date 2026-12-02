import { accounts } from "./accounts.ts";
import { environments } from "./environments.ts";
import { github } from "./github.ts";
import { host } from "./host.ts";
import { machinesLifecycleFeature } from "./machines-lifecycle.ts";
import { mcp } from "./mcp.ts";
import { modelRoute } from "./model-route.ts";
import { move } from "./move.ts";
import { repos } from "./repos.ts";
import type { Feature } from "./types.ts";

// One import and one entry per feature. Keep sorted by name; merges stay one-line.
export const FEATURES: Feature[] = [
  accounts,
  environments,
  github,
  host,
  machinesLifecycleFeature,
  mcp,
  modelRoute(),
  move,
  repos,
];
