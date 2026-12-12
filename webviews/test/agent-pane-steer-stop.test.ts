// Queue and steer while a turn runs, in the real agent pane: Stop says Stopping until acpmux ends the turn, and a forced end reads as a
// plain stop.
// The page, the stand-in acpmux daemon and every case are in support/steerPane.ts.
import { requireBrowserLane } from "./support/requireBrowserLane";
import { steerPaneTests } from "./support/steerPane";

await requireBrowserLane("agent-pane-steer-stop.test.ts", async () => {
  await steerPaneTests("stop");
});
