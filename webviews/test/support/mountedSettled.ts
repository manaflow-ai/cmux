// A chat that opens at its latest row mounts the rows in view in its first commit and the rows around
// the view after it: the shipped list in one step after the first frame painted (`openSettled`), the
// anchored list a few rows a frame until its window reaches a viewport and a half each side
// (list/listEngine.ts `STEP_ROWS`). Each row that mounts over the view is measured, and the rows under
// it are placed again. A test whose premise is the transcript at rest (what one streamed token costs,
// where a row is found among the mounted ones) waits here until no row has mounted or left for a few
// frames, on either list. The anchored list then draws once more: its passes place the rows on the page
// with no render, and one render brings React's props level once they are quiet (`LEVEL_MS`, 180 ms).
// That render compares every mounted row's frame once, so a count per token starts after it.
import { act } from "react";
import { openSettled } from "./openSettled";

type Page = {
  requestAnimationFrame(callback: () => void): number;
  document: { querySelectorAll(selector: string): { length: number } };
};

/// Frames in a row with the same mounted rows before the transcript counts as at rest.
const STILL_FRAMES = 4;
/// The most frames waited: a window that never settles fails the test's own assertions, not this wait.
const MOST_FRAMES = 240;

/// Longer than the anchored list's wait before the render that brings React's props level, in ms.
const LEVEL_WAIT_MS = 260;

/// Waits out the open (`openSettled`), then until the mounted rows stay the same for a few frames,
/// then for the anchored list's one render after its passes are quiet.
export async function mountedSettled(window: Page) {
  await openSettled(window);
  const frame = () => new Promise<void>((resolve) => window.requestAnimationFrame(() => resolve()));
  let mounted = -1;
  let still = 0;
  for (let waited = 0; waited < MOST_FRAMES && still < STILL_FRAMES; waited += 1) {
    await act(async () => {
      await frame();
    });
    const now = window.document.querySelectorAll(".acpmux-row").length;
    still = now === mounted ? still + 1 : 0;
    mounted = now;
  }
  await act(async () => {
    // fixed-wait: the anchored list's level render runs on a timer after its last pass, with no mark on the page to wait for.
    await new Promise((resolve) => setTimeout(resolve, LEVEL_WAIT_MS));
    await frame();
  });
}
