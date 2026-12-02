import { environments } from "./environments.ts";
import { repos } from "./repos.ts";
import type { Feature } from "./types.ts";

// One import and one entry per feature. Keep sorted by name; merges stay one-line.
export const FEATURES: Feature[] = [
  environments,
  repos,
];
