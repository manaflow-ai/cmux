import { accounts } from "./accounts.ts";
import { activity } from "./activity.ts";
import { environments } from "./environments.ts";
import { folders } from "./folders.ts";
import { fsFeature } from "./fs.ts";
import { github } from "./github.ts";
import { harnesses } from "./harnesses.ts";
import { host } from "./host.ts";
import { knowledge } from "./knowledge.ts";
import { machinesLifecycleFeature } from "./machines-lifecycle.ts";
import { mcp } from "./mcp.ts";
import { modelRouteFeature } from "./model-route.ts";
import { move } from "./move.ts";
import { netFeature } from "./net.ts";
import { projects } from "./projects.ts";
import { repos } from "./repos.ts";
import { termFeature } from "./term.ts";
import type { Feature } from "./types.ts";

// One import and one entry per feature. Keep sorted by name; merges stay one-line.
export const FEATURES: Feature[] = [
  accounts,
  activity,
  environments,
  folders,
  fsFeature,
  github,
  harnesses,
  host,
  knowledge,
  machinesLifecycleFeature,
  mcp,
  modelRouteFeature,
  move,
  netFeature,
  projects,
  repos,
  termFeature,
];
