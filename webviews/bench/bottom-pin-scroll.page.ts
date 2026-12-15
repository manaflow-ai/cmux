// The page of bench/bottom-pin-scroll.bench.ts: a transcript-like scroller with rows streaming in while
// the reader scrolls, and its scroll handler in one of two arms.
import { BottomPin } from "../src/ui/bottomPin";

const SLACK = 24;
const ROWS = 1500;

declare global {
  interface Window {
    runBottomPin(arm: "read" | "pin", frames: number): Promise<{ ms: number[]; pinnedOk: boolean }>;
  }
}

function row(i: number): HTMLElement {
  const p = document.createElement("p");
  p.style.margin = "0 0 8px";
  p.textContent = `row ${i}: ` + "streamed words wrap across the line and lay out again ".repeat(1 + (i % 4));
  return p;
}

window.runBottomPin = (arm, frames) =>
  new Promise((resolve) => {
    const scroller = document.createElement("div");
    scroller.style.cssText = "height:600px;width:420px;overflow:auto;font:13px/18px system-ui";
    for (let i = 0; i < ROWS; i++) scroller.append(row(i));
    const clock = document.createElement("span");
    document.body.append(clock, scroller);
    scroller.scrollTop = scroller.scrollHeight;

    let atBottom = true;
    const pin = new BottomPin(SLACK);
    pin.measure(scroller);
    const ms: number[] = [];
    let spent = 0;
    scroller.addEventListener("scroll", () => {
      const start = performance.now();
      if (arm === "read") atBottom = scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight <= SLACK;
      else pin.scrolled(scroller); // its frame read is timed below, with the frame's forced layout
      spent += performance.now() - start;
    });
    const pinned = () => (arm === "read" ? atBottom : pin.pinned);

    let frame = 0;
    let pinnedOk = true;
    const tick = () => {
      // Another view's frame work registered before the scroll's (a clock, a fade): it writes the DOM.
      clock.textContent = String(frame);
      requestAnimationFrame(() => {
        // The time this frame's layout reads cost, measured as the frame's own forced layout.
        const start = performance.now();
        void document.body.offsetHeight;
        ms.push(spent + performance.now() - start);
        spent = 0;
        frame++;
        if (frame >= frames) {
          scroller.remove();
          clock.remove();
          resolve({ ms, pinnedOk });
          return;
        }
        // A task between frames: a row streams in and, pinned, the owner follows it; the reader scrolls
        // (up for a stretch, back down to the bottom for a stretch).
        setTimeout(() => {
          scroller.append(row(ROWS + frame));
          if (pinned()) {
            scroller.scrollTop = scroller.scrollHeight;
            if (arm === "pin") pin.measure(scroller);
          }
          const phase = Math.floor(frame / 40) % 2;
          if (phase === 1) scroller.scrollTop -= 6;
          else scroller.scrollTop = scroller.scrollHeight;
          if (phase === 0 && frame % 40 > 2 && !pinned()) pinnedOk = false;
          requestAnimationFrame(tick);
        }, 0);
      });
    };
    requestAnimationFrame(tick);
  });
