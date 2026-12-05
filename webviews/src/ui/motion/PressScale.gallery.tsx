// l10n-allow-file: gallery labels are fixture content, not shipped UI.
import type { CSSProperties } from "react";
import { componentEntry } from "../../gallery/format";
import type { Play } from "../../gallery/play";

type PressProps = { scale: string };

/** Three buttons under one --cmux-press-scale: a text button, an icon button and a menu trigger,
 * which keeps its size (desktop.css, Press). */
function PressDemo({ scale }: PressProps) {
  const row: CSSProperties = { display: "flex", gap: 12, padding: 24, alignItems: "center" };
  const button: CSSProperties = {
    padding: "6px 14px",
    borderRadius: 8,
    border: "1px solid color-mix(in srgb, currentColor 18%, transparent)",
    background: "color-mix(in srgb, currentColor 6%, transparent)",
    color: "inherit",
    font: "inherit",
  };
  return (
    <div style={{ ...row, ["--cmux-press-scale" as string]: scale }}>
      <button type="button" style={button}>
        Send
      </button>
      <button type="button" style={button} aria-label="Attach">
        +
      </button>
      <button type="button" style={button} aria-haspopup="menu">
        Model
      </button>
    </div>
  );
}

// Holds the pointer down on Send, so the stage draws the pressed frame.
const holdSend: Play = async (ctx) => {
  await ctx.pointer.down({ role: "button", name: "Send" });
};

// The thread-workspace look sets 0.97: the reference app's Button, `[&:active:not([aria-haspopup])]:scale-[0.97]`
// with `transition-[box-shadow,scale]` at the default 150 ms. cmux's own default stays no press
// (ui.motion-hover-feedback: press-dip rejected), so only a look opts in.
export default componentEntry<PressProps>({
  id: "ui.motion-press-scale",
  title: "Press scale (a look's --cmux-press-scale)",
  area: "UI primitives",
  height: 120,
  covers: ["pages/shared/desktop.css"],
  load: async () => PressDemo,
  variants: {
    off: { note: "cmux's default: 1, no press.", props: { scale: "1" }, play: holdSend },
    measured: {
      note: "0.97 over 150 ms, the reference app's press; the thread-workspace look's value.",
      props: { scale: "0.97" },
      play: holdSend,
    },
    deep: { note: "0.94: a deeper press, for comparison.", props: { scale: "0.94" }, play: holdSend },
  },
});
