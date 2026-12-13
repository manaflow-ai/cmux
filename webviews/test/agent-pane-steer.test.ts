// Queue and steer while a turn runs, in the real agent pane: Enter queues behind the running turn, ⌘Enter to an agent that cannot steer,
// a queued prompt refused at its turn, steers acpmux took, and slash commands.
// The page, the stand-in acpmux daemon and every case are in support/steerPane.ts.
import { requireBrowserLane } from "./support/requireBrowserLane";
import { steerPaneTests } from "./support/steerPane";

await requireBrowserLane("agent-pane-steer.test.ts", async () => {
  await steerPaneTests("queue");
});
