import { host } from "./host.ts";
import { move } from "./move.ts";
import type { MachineExt } from "./types.ts";

// One import and one entry per machine extension. Keep sorted by ns; merges stay one-line.
export const MACHINE_EXTS: MachineExt[] = [
  host,
  move,
];
