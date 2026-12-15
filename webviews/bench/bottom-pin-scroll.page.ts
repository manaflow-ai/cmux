// The page of bench/bottom-pin-scroll.bench.ts: a stick-to-bottom panel (the subagent transcript, the
// worktree setup log) beside a chat that streams too, the reader scrolling the panel; its scroll
// handler in one of two arms.
import { BottomPin } from "../src/ui/bottomPin";

const SLACK = 24;

declare global {
  interface Window {
    runBottomPin(arm: "read" | "pin", frames: number): Promise<{ ms: number[]; wrong: number }>;
  }
}

function row(i: number): HTMLElement {
  const p = document.createElement("p");
  p.style.margin = "0 0 8px";
  p.textContent = `row ${i}: ` + "streamed words wrap across the line and lay out again ".repeat(1 + (i % 4));
  return p;
}

function column(rows: number): HTMLElement {
  const box = document.createElement("div");
  box.style.cssText = "height:600px;width:420px;overflow:auto;font:13px/18px system-ui;display:inline-block";
  for (let i = 0; i < rows; i++) box.append(row(i));
  return box;
}

window.runBottomPin = (arm, frames) =>
  new Promise((resolve) => {
    document.body.textContent = "";
    const chat = column(3000);
    const panel = column(1500);
    const clock = document.createElement("span");
    document.body.append(clock, chat, panel);
    panel.scrollTop = panel.scrollHeight;

    let atBottom = true;
    const pin = new BottomPin(SLACK);
    pin.measure(panel);
    const pinned = () => (arm === "read" ? atBottom : pin.pinned);

    const ms: number[] = [];
    let start: number | undefined;
    let frame = 0;
    let wrong = 0;
    // The arm's handler.
    panel.addEventListener("scroll", () => {
      start ??= performance.now();
      if (arm === "read") atBottom = panel.scrollHeight - panel.scrollTop - panel.clientHeight <= SLACK;
      else pin.scrolled(panel);
    });
    // The frame's end, asked for after the arm's own frame read: the frame's layout, forced.
    panel.addEventListener("scroll", () => requestAnimationFrame(end));
    const end = () => {
      void document.body.offsetHeight;
      ms.push(performance.now() - (start ?? performance.now()));
      start = undefined;
      // Down the first half of each 40 frames the reader stays at the bottom; then scrolls up.
      const up = Math.floor(frame / 40) % 2 === 1;
      if (frame % 40 > 2 && pinned() === up) wrong++;
      if (++frame >= frames) {
        resolve({ ms, wrong });
        return;
      }
      setTimeout(task, 0);
    };
    // Another view's frame work, asked for before the scroll: it writes the DOM in the frame.
    const otherView = () => {
      start ??= performance.now();
      clock.textContent = `frame ${frame}`;
    };
    // A task between frames: a row streams into the panel and, pinned, the panel follows it; the chat
    // beside it streams; the reader scrolls (a nudge that stays at the bottom, or up).
    const task = () => {
      panel.append(row(frame));
      if (arm === "read" ? atBottom : pin.pinnedAt(panel)) panel.scrollTop = panel.scrollHeight;
      if (arm === "pin") pin.measure(panel);
      const up = Math.floor(frame / 40) % 2 === 1;
      panel.scrollTop -= up ? 40 : 4;
      chat.append(row(frame));
      requestAnimationFrame(otherView);
    };
    task();
  });
