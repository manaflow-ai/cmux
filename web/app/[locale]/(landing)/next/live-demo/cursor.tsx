import type { Cursor as C } from "./model";

/**
 * The fake macOS arrow pointer. Each glide takes `dur` ms on an ease-in-out
 * curve; a press shrinks the arrow and drops a ring under it.
 */
export function Cursor({ c }: { c: C }) {
  return (
    <div
      className={`cursor${c.shown ? " shown" : ""}${c.down ? " down" : ""}`}
      style={{
        transform: `translate(${c.x}px, ${c.y}px)`,
        transitionDuration: `${c.dur}ms, 200ms`,
      }}
    >
      <span className="click-ring" />
      <svg width="22" height="30" viewBox="0 0 22 30" className="arrow">
        <path
          d="M2 1.8v22.6l5.4-5.2 3.6 8.4 3.6-1.5-3.5-8.3h7.6L2 1.8z"
          fill="#000"
          stroke="#fff"
          strokeWidth="1.6"
          strokeLinejoin="round"
        />
      </svg>
    </div>
  );
}
