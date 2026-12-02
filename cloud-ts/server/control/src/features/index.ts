import { host } from "./host.ts";
import { move } from "./move.ts";
import type { Feature } from "./types.ts";

// One import and one entry per feature. Keep sorted by name; merges stay one-line.
export const FEATURES: Feature[] = [
  host,
  move,
];
