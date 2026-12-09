import { useLayoutEffect, useRef } from "react";
import type { Line, TerminalTab } from "./model";

function LineView({ line }: { line: Line }) {
  if (typeof line === "string") return <div className="tl">{line || " "}</div>;
  return (
    <div className="tl">
      {line.map((s, i) => (
        <span
          key={i}
          className={s.bg ? "rv" : undefined}
          style={{ color: s.c, fontWeight: s.b ? 700 : undefined, background: s.bg }}
        >
          {s.t}
        </span>
      ))}
    </div>
  );
}

/**
 * A Ghostty terminal: GitHub Dark colors, JetBrains Mono. Text starts at the
 * top and scrolls once the screen is full, like a real scrollback.
 */
export function TerminalView({ tab, focused }: { tab: TerminalTab; focused: boolean }) {
  const ref = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const el = ref.current;
    if (el) el.scrollTop = el.scrollHeight;
  });
  return (
    <div className="term" ref={ref}>
      <div className="term-lines">
        {tab.lines.map((l, i) => (
          <LineView key={i} line={l} />
        ))}
        {!tab.busy && (
          <div className="tl">
            <span>{tab.prompt}</span>
            <span>{tab.input}</span>
            <span className={`tcursor${focused ? " on" : ""}`}> </span>
          </div>
        )}
      </div>
    </div>
  );
}
