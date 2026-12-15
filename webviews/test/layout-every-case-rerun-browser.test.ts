// cmux-web-test-timeout: 600
// The layout-shift cases flag the same in every run of the same tree (test/support/layoutEveryCase.ts):
// three cases whose flag counts moved run to run on real frames (huge/zoom 24, 27 and 30; table/zoom 36,
// 41 and 44), and a wheel burst, each played three times in a fresh browser on the frames' clock.
// Leo, 2026-12-15: "make sure you have lots of virtual clock and optimized fast meaningful ci".
import { layoutEveryCaseRerun } from "./support/layoutEveryCase";
import { requireBrowserLane } from "./support/requireBrowserLane";

const file = "layout-every-case-rerun-browser.test.ts";
await requireBrowserLane(file, () =>
  layoutEveryCaseRerun({ file, ids: ["huge/zoom", "table/zoom", "code-fence/scroll-burst"], runs: 3 }),
);
