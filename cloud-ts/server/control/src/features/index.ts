import { fsFeature } from "./fs.ts";
import { netFeature } from "./net.ts";
import { termFeature } from "./term.ts";
import type { Feature } from "./types.ts";

// One import and one entry per feature. Keep sorted by name; merges stay one-line.
export const FEATURES: Feature[] = [
  fsFeature,
  netFeature,
  termFeature,
];
