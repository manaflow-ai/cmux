// cmux-web-test-timeout: 600
// Part 12 of 12 of every layout-shift case in the agent chat (test/support/layoutEveryCase.ts has the gate,
// the cases it plays and why they are split). Leo, 2026-11-22: "EVERY POSSIBLE CASE, NO MATTER HOW WILD".
import { layoutEveryCase } from "./support/layoutEveryCase";
import { requireBrowserLane } from "./support/requireBrowserLane";

const file = "layout-every-case-browser-12.test.ts";
await requireBrowserLane(file, () => layoutEveryCase({ file, part: 12 }));
