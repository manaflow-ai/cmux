import { activity } from "./activity.ts";
import { knowledge } from "./knowledge.ts";
import { projects } from "./projects.ts";
import type { Feature } from "./types.ts";

// One import and one entry per feature. Keep sorted by name; merges stay one-line.
export const FEATURES: Feature[] = [
  activity,
  knowledge,
  projects,
];
