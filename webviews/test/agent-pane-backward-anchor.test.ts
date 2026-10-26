// cmux-web-test-timeout: 180
import { test } from "bun:test";
import { requireBrowserLane } from "./support/requireBrowserLane";

await requireBrowserLane("agent-pane-backward-anchor.test.ts", async () => {
  test("remote beforeSeq pages preserve visible row identity and offset, then reach the final bottom", async () => {
    // One fixture and oracle for both the enforced regression and standalone numbers/captures.
    const { runBackwardAnchorRegression } = await import("../scripts/agent-pane/backward-anchor.harness");
    await runBackwardAnchorRegression();
  }, 150_000);
});
