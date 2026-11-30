// l10n-allow-file: gallery stress fixture for the native tab row, not shipped UI.
// The tab row's backing in a see-through window (CmuxNextDesign/TabRowBacking.swift, Rust
// tokens::frame_tone::row_backing): two-tone or gooey on, the window at 30 % or 60 % tint over a busy desktop or
// a picture. "Before" is the row as it was (nothing under it but the window tint, so the desktop shows under the
// titles and the selected card is a hole); "after" lays the theme's surface under the row at the least alpha
// that keeps unselected labels at 3:1 and the selected one at 4.5:1 over a black and a white desktop.

import { THEMES, type Backdrop, type Theme } from "./tabRowBackingCases";

const BACKDROPS: Record<Backdrop, string> = {
  busy: "repeating-linear-gradient(45deg, #000 0 14px, #fff 14px 28px), #808080",
  picture: "linear-gradient(120deg, #f2c14e 0%, #f78154 30%, #4d9078 60%, #1b2a41 100%)",
};

function hexAlpha(hex: string, alpha: number): string {
  const n = Number.parseInt(hex.slice(1), 16);
  return `rgba(${(n >> 16) & 255}, ${(n >> 8) & 255}, ${n & 255}, ${alpha})`;
}

function Row({
  theme,
  tint,
  alpha,
  numbers,
  label,
}: {
  theme: Theme;
  tint: number;
  alpha: number;
  numbers: [number, number];
  label: string;
}) {
  return (
    <div
      style={{
        position: "relative",
        height: 64,
        background: hexAlpha(theme.surface, tint),
      }}
    >
      <div
        style={{
          position: "absolute",
          inset: 0,
          background: `linear-gradient(${hexAlpha(theme.surface, alpha)} 0 70%, ${hexAlpha(theme.surface, 0)} 100%)`,
        }}
      />
      <div
        style={{
          position: "relative",
          display: "flex",
          gap: 4,
          padding: "8px 8px 0",
          fontSize: "var(--text-control)",
        }}
      >
        <span
          style={{
            padding: "calc(var(--spacing) * 1.5) calc(var(--spacing) * 3)",
            borderRadius: "8px 8px 0 0",
            background: hexAlpha(theme.surface, 0),
            color: theme.selected,
          }}
        >
          main.rs
        </span>
        <span
          style={{
            padding: "calc(var(--spacing) * 1.5) calc(var(--spacing) * 3)",
            color: theme.label,
          }}
        >
          notes.md
        </span>
        <span
          style={{
            padding: "calc(var(--spacing) * 1.5) calc(var(--spacing) * 3)",
            color: theme.label,
          }}
        >
          server.ts
        </span>
      </div>
      <div
        style={{
          position: "absolute",
          right: 8,
          bottom: "calc(var(--spacing) * 1.5)",
          fontFamily: "ui-monospace, monospace",
          fontSize: "var(--text-caption)",
          color: theme.selected,
          background: hexAlpha(theme.surface, 0.85),
          padding: "0 var(--spacing)",
        }}
      >
        {label}: {numbers[0].toFixed(2)} / {numbers[1].toFixed(2)}
      </div>
    </div>
  );
}

/** Before and after per theme and tint, over `backdrop`. */
export function TabRowBacking({ backdrop }: { backdrop: Backdrop }) {
  return (
    <div
      style={{
        display: "grid",
        gridTemplateColumns: "1fr 1fr",
        gap: 12,
        padding: 12,
        background: BACKDROPS[backdrop],
      }}
    >
      {THEMES.flatMap(({ theme, cases }) =>
        cases.flatMap((c) => [
          <Row
            key={`${theme.name}-${c.tint}-b`}
            theme={theme}
            tint={c.tint}
            alpha={0}
            numbers={c.before}
            label={`${theme.name} ${c.tint * 100}% before`}
          />,
          <Row
            key={`${theme.name}-${c.tint}-a`}
            theme={theme}
            tint={c.tint}
            alpha={c.alpha}
            numbers={c.after}
            label={`after α${c.alpha}`}
          />,
        ]),
      )}
    </div>
  );
}
