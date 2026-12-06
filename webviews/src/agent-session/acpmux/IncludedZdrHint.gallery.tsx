// l10n-allow-file: gallery fixtures, not shipped UI.
import { componentEntry } from "../../gallery/format";
import type { Play } from "../../gallery/play";
import { providerMarkId } from "../shared/harnessIcons";
import { IncludedZdrHint } from "./IncludedZdrHint";

type HintProps = Parameters<typeof IncludedZdrHint>[0];
type Props = HintProps & { docked?: boolean };

const onSeeHow = () => undefined;
const onClose = () => undefined;
const mark = providerMarkId("particle");

/// The hint as a chat pane stacks it: in the dock, over the composer, whose column the pane's own rules give
/// (styles.css `.acpmux-composer`, bottomStack.css `.acpmux-dock`). The block under it stands where the composer
/// card stands.
function Stage({ docked, ...props }: Props) {
  if (!docked) return <IncludedZdrHint {...props} />;
  return (
    <div className="acpmux-dock" style={{ ["--cv-inset" as string]: "max(18px, calc((100% - 760px) / 2))" }}>
      <IncludedZdrHint {...props} />
      <div className="acpmux-composer">
        <div
          data-testid="stage-composer-card"
          style={{
            height: 76,
            // The real card's narrow outset (composerLocation.css), which the stack's parts follow.
            marginInline: "calc(-1 * var(--acpmux-stack-outset, 0px))",
            borderRadius: 12,
            background: "var(--acpmux-composer-bg, var(--ds-surface-card))",
          }}
        />
      </div>
    </div>
  );
}

/// The strip takes the composer card's two edges, is one line, and its buttons keep their size, at every width.
const fitsComposer: Play = async (ctx) => {
  const box = (selector: string) => ctx.document.querySelector<HTMLElement>(selector)?.getBoundingClientRect();
  await ctx.waitFor(() => (box(".acpmux-cloud-hint")?.height ?? 0) > 20);
  const strip = box(".acpmux-cloud-hint")!;
  const card = box('[data-testid="stage-composer-card"]')!;
  if (Math.abs(strip.left - card.left) > 1 || Math.abs(strip.right - card.right) > 1)
    throw new Error(`the hint spans ${strip.left}-${strip.right}, the composer ${card.left}-${card.right}`);
  if (strip.height > 34) throw new Error(`the hint is ${strip.height}px tall: more than one line`);
  const seeHow = box('[data-testid="included-zdr-hint-see-how"]')!;
  const close = box('[data-testid="included-zdr-hint-close"]')!;
  if (seeHow.height < 24 || close.width < 24 || close.right > strip.right || seeHow.left < strip.left)
    throw new Error("the hint's buttons lost their size or left the strip");
  const middle = strip.top + strip.height / 2;
  for (const button of [seeHow, close])
    if (Math.abs(button.top + button.height / 2 - middle) > 1)
      throw new Error("a hint button is off the strip's middle");
  if (!ctx.document.querySelector(".acpmux-cloud-hint-icon svg")) throw new Error("the hint draws no mark");
};

export default componentEntry<Props>({
  id: "agent-pane.included-zdr-hint",
  title: "Zero data retention hint over a Cloud chat's composer",
  area: "Agent pane",
  covers: ["agent-session/acpmux/IncludedZdrHint.tsx#IncludedZdrHint"],
  pane: true,
  load: () => Promise.resolve(Stage),
  widths: { narrow: 360, normal: 640, wide: 900 },
  height: 120,
  variants: {
    line: {
      note: "One quiet row in the Cloud hint's look, for a person on the plan's included model in zero data retention: the provider's mark, that the mode is on and how much more included usage turning it off gives (the backend's multiplier), See how opens the consent sheet, and the X closes it for the install. A narrow pane shows the short form on the same one line.",
      props: { times: 3, mark, onSeeHow, onClose },
    },
    "other-multiplier": {
      note: "The number is whatever the backend says; the page writes none.",
      props: { times: 2, mark, onSeeHow, onClose },
    },
    "no-mark": {
      note: "With no provider the page knows a mark for, the cloud glyph leads the row as before.",
      props: { times: 3, onSeeHow, onClose },
    },
    "over-composer": {
      height: 150,
      note: "In a chat pane: the row takes the composer card's left and right edges at every width, never the pane's, on one line with See how and the X at their own size.",
      props: { times: 3, mark, docked: true, onSeeHow, onClose },
      play: fitsComposer,
    },
  },
});
