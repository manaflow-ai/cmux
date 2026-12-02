import { fsExt } from "./fs.ts";
import { netExt } from "./net.ts";
import { termExt } from "./term.ts";
import type { MachineExt } from "./types.ts";

// One import and one entry per machine extension. Keep sorted by ns; merges stay one-line.
export const MACHINE_EXTS: MachineExt[] = [
  fsExt,
  netExt,
  termExt,
];
