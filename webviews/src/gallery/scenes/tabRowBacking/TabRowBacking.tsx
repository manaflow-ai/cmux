// l10n-allow-file: gallery stress fixture for the native tab row, not shipped UI.
// The tab row's backing in a see-through window (CmuxNextDesign/TabRowBacking.swift, Rust
// tokens::frame_tone::row_backing): two-tone or gooey on, the window at 30 % or 60 % tint over a busy desktop or
// a picture. "Before" is the row as it was (nothing under it but the window tint, so the desktop shows under the
// titles and the selected card is a hole); "after" lays the theme's surface under the row at the least alpha
// that keeps unselected labels at 3:1 and the selected one at 4.5:1 over a black and a white desktop.

export type Backdrop = "busy" | "picture";
export type Theme = {
  name: string;
  surface: string;
  label: string;
  selected: string;
};
export type Case = {
  tint: number;
  alpha: number;
  before: [number, number];
  after: [number, number];
};

/** The solver's numbers (cargo test row_backing_stress_numbers): worst of a black and a white desktop. */
export const THEMES: { theme: Theme; cases: Case[] }[] = [
  {
    theme: {
      name: "One Dark",
      surface: "#282C34",
      label: "#9DA5B4",
      selected: "#FFFFFF",
    },
    cases: [
      { tint: 0.3, alpha: 0.76, before: [1.37, 1.83], after: [3.1, 8.1] },
      { tint: 0.6, alpha: 0.57, before: [1.53, 3.94], after: [3.1, 8.1] },
    ],
  },
  {
    theme: {
      name: "Light",
      surface: "#FFFFFF",
      label: "#5C5C5C",
      selected: "#1F1F1F",
    },
    cases: [
      { tint: 0.3, alpha: 0.57, before: [1.29, 1.93], after: [3.07, 7.82] },
      { tint: 0.6, alpha: 0.25, before: [2.28, 5.79], after: [3.07, 7.82] },
    ],
  },
  {
    theme: {
      name: "Dark",
      surface: "#1E1E1E",
      label: "#9D9D9D",
      selected: "#D4D4D4",
    },
    cases: [
      { tint: 0.3, alpha: 0.71, before: [1.43, 1.29], after: [3.08, 5.89] },
      { tint: 0.6, alpha: 0.5, before: [1.59, 2.98], after: [3.08, 5.89] },
    ],
  },
];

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
          font: "12px system-ui",
        }}
      >
        <span
          style={{
            padding: "6px 12px",
            borderRadius: "8px 8px 0 0",
            background: hexAlpha(theme.surface, 0),
            color: theme.selected,
          }}
        >
          main.rs
        </span>
        <span style={{ padding: "6px 12px", color: theme.label }}>notes.md</span>
        <span style={{ padding: "6px 12px", color: theme.label }}>server.ts</span>
      </div>
      <div
        style={{
          position: "absolute",
          right: 8,
          bottom: 6,
          font: "11px ui-monospace, monospace",
          color: theme.selected,
          background: hexAlpha(theme.surface, 0.85),
          padding: "1px 4px",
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
