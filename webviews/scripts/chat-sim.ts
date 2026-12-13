#!/usr/bin/env bun
// Generate ignored design-token build output before Bun evaluates the simulator's module graph.
// The simulator imports pane code directly, so static imports can reach the generated token list
// before a test preload or Vite has had a chance to create it.
import { writeDesignScale } from "./pages/gen-design-scale.mjs";

writeDesignScale({ log: () => {} });
await import("./chat-sim-main.ts");
