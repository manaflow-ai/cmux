// The page of bench/outline-scroll.bench.ts: the Markdown file pane's outline (MarkdownOutlineRail)
// under a React Profiler, its list scrolled a step a frame.
import { Profiler, useRef } from "react";
import { createRoot } from "react-dom/client";
// The bench may resolve this import to a copy of MarkdownFilePane.tsx from another commit (OUTLINE_MODULE).
import { MarkdownOutlineRail } from "../src/pages/files/MarkdownFilePane";

declare global {
  interface Window {
    runOutlineScroll(events: number): Promise<{ commits: number; ms: number[] }>;
  }
}

const headings = Array.from({ length: 120 }, (_, i) => ({
  pos: i * 10,
  slug: `h-${i}`,
  text: `Heading ${i}: a section of the document`,
  level: 1 + (i % 3),
}));

let commits = 0;
let renderMs = 0;

function Outline() {
  const body = useRef<HTMLDivElement | null>(null);
  const scroll = useRef<HTMLDivElement | null>(null);
  const host = useRef<HTMLDivElement | null>(null);
  return (
    <Profiler
      id="outline"
      onRender={(_id, _phase, actual) => {
        commits++;
        renderMs += actual;
      }}
    >
      <MarkdownOutlineRail
        headings={headings as never}
        activeHeading={0}
        bodyRef={body}
        scrollRef={scroll}
        hostRef={host}
        measureKey="bench"
        onJump={() => {}}
      />
    </Profiler>
  );
}

const style = document.createElement("style");
style.textContent = `.fv-outline-panel{position:absolute;left:0;width:260px;overflow:hidden;display:flex}
.fv-outline-list{overflow:auto;margin:0;padding:0;list-style:none;font:13px/20px system-ui}`;
document.head.append(style);
const root = document.createElement("div");
document.body.append(root);
createRoot(root).render(<Outline />);

window.runOutlineScroll = (events) =>
  new Promise((resolve) => {
    const list = document.querySelector<HTMLElement>(".fv-outline-list")!;
    commits = 0;
    const ms: number[] = [];
    let event = 0;
    const step = () => {
      const before = renderMs;
      requestAnimationFrame(() => {
        // React's render time for the outline since the last frame (Profiler actualDuration).
        ms.push(renderMs - before);
        if (++event >= events) {
          resolve({ commits, ms });
          return;
        }
        // Down then back up, so both fades turn on and off along the way.
        list.scrollTop += event < events / 2 ? 6 : -6;
        step();
      });
    };
    list.scrollTop = 0;
    step();
  });
