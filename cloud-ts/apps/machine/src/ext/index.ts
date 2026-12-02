import { github } from "./github.ts";
import { host } from "./host.ts";
import { modelRouteExt } from "./model-route.ts";
import { move } from "./move.ts";
import { repo } from "./repo.ts";
import type { MachineExt } from "./types.ts";

// One import and one entry per machine extension. Keep sorted by ns; merges stay one-line.
export const MACHINE_EXTS: MachineExt[] = [
  github,
  host,
  modelRouteExt,
  move,
  repo,
];
