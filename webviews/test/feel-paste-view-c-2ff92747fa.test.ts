import { describe, setDefaultTimeout, test } from "bun:test";
import { click } from "./feel/cursor";
import { record } from "./feel/probe";
import { chromiumLaunches, expectPass, feelStage } from "./feel/stage";
import { requireBrowserLane } from "./support/requireBrowserLane";

const placements = [
  {
    name: "strip",
    entry: "agent-pane.text-attachment-card",
    variant: "page",
    chip: ".acpmux-attachment-pasted:not([data-text-kind])",
  },
  {
    name: "inline",
    entry: "agent-pane.composer",
    variant: "text-pasted-inline",
    chip: '[data-inline-attachment] .acpmux-md-inline-chip[data-preview="text"]',
  },
];

await requireBrowserLane("feel-paste-view-c-2ff92747fa.test.ts", async () => {
  setDefaultTimeout(150_000);
  if (!(await chromiumLaunches())) {
    throw new Error("The measurement requires Chromium");
  }

  for (const placement of placements) {
    describe(placement.name, () => {
      const selector = placement.chip + ' button[aria-haspopup="dialog"]';
      const viewer = '.acpmux-paste-view__text';
      const { scenario } = feelStage({
        entry: placement.entry,
        variant: placement.variant,
        component: "paste-view-" + placement.name,
        viewport: { width: 480, height: 700 },
      });

      for (const wobble of [0, 2]) {
        test("opens the paste with " + wobble + " px of cursor wobble", async () => {
          expectPass(await scenario("click-" + wobble, async (page, verdicts) => {
            const button = page.locator(selector);
            await button.click({ trial: true });
            const rect = (await button.boundingBox())!;
            const trace = await record(
              page,
              { boxes: { viewer } },
              () => click(page, { x: rect.x + rect.width / 2, y: rect.y + rect.height / 2 }, { wobble }),
            );
            const clickEvents = trace.events.filter((event) => event.type === "click");
            const event = clickEvents[0];
            const firstFrame = event && trace.frames.find((frame) => {
              const box = frame.boxes.viewer;
              return frame.t >= event.t && box && box.w > 0 && box.h > 0;
            });
            verdicts.equals("click events", clickEvents.length, 1);
            verdicts.equals("viewer rendered after click", Number(Boolean(firstFrame)), 1);
            const numbers = {
              placement: placement.name,
              wobblePx: wobble,
              frames: trace.frames.length,
              clickToViewerFrameMs: firstFrame && event ? Math.round(firstFrame.t - event.t) : null,
            };
            console.log("PASTE_VIEW_FEEL " + JSON.stringify(numbers));
            return numbers;
          }));
        });
      }
    });
  }
});
