import { BROWSER_TOOLBAR_ICONS } from "./browserToolbarIconPaths";

/** Renders an exact cmux browser toolbar glyph on the 24x24 icon grid at 14px. */
export function BrowserToolbarIcon({ name, className }: { name: string; className?: string }) {
  const ops = BROWSER_TOOLBAR_ICONS[name];
  if (!ops) return null;
  return (
    <svg viewBox="0 0 24 24" width={14} height={14} aria-hidden="true" className={className}>
      {ops.map((item) =>
        item.op === "fill" ? (
          <path key={item.d} d={item.d} fill="currentColor" />
        ) : (
          <path
            key={item.d}
            d={item.d}
            fill="none"
            stroke="currentColor"
            strokeWidth={item.w}
            strokeLinecap="round"
            strokeLinejoin="round"
          />
        ),
      )}
    </svg>
  );
}
