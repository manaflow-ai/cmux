// Queue and steer while a turn runs, in the real agent pane: Esc stops the turn on a second press, and what puts Stop back between the presses.
// The page, the stand-in acpmux daemon and every case are in support/steerPane.ts.
import { requireBrowserLane } from "./support/requireBrowserLane";
import { steerPaneTests } from "./support/steerPane";

await requireBrowserLane("agent-pane-steer-esc.test.ts", async () => {
  await steerPaneTests("esc");
});
