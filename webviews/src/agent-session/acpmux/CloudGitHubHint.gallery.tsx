// l10n-allow-file: gallery fixtures, not shipped UI.
import { componentEntry } from "../../gallery/format";
import type { Play } from "../../gallery/play";
import { CloudGitHubHint } from "./CloudGitHubHint";

type HintProps = Parameters<typeof CloudGitHubHint>[0];
type Props = HintProps & { docked?: boolean };

const base: HintProps = {
  onSetUp: () => undefined,
  onClose: () => undefined,
};

/// The hint as a chat pane stacks it: in the dock, directly above the composer card, taking the
/// composer card's column width at every pane size.
function Stage({ docked, ...props }: Props) {
  if (!docked) return <CloudGitHubHint {...props} />;
  return (
    <div className="acpmux-dock" style={{ ["--cv-inset" as string]: "max(18px, calc((100% - 760px) / 2))" }}>
      <CloudGitHubHint {...props} />
      <div
        data-testid="stage-composer-card"
        style={{
          height: 82,
          marginInline: "calc(var(--cv-inset, max(18px, calc((100% - 760px) / 2))) - var(--acpmux-stack-outset, 0px))",
          borderRadius: 12,
          background: "var(--acpmux-composer-bg, var(--ds-surface-card))",
          padding: "12px 14px",
          boxSizing: "border-box",
          color: "var(--agent-muted)",
          fontSize: 13,
          display: "flex",
          flexDirection: "column",
          justifyContent: "space-between",
        }}
      >
        <span>Ask anything on Cloud…</span>
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            opacity: 0.7,
            fontSize: 12,
          }}
        >
          <span>Cloud · No folder</span>
          <span>↵</span>
        </div>
      </div>
    </div>
  );
}

/// The strip aligns edge-to-edge with the composer card, stays on one line, and keeps Set up and X
/// at their own size across every pane width.
const fitsComposer: Play = async (ctx) => {
  const box = (selector: string) => ctx.document.querySelector<HTMLElement>(selector)?.getBoundingClientRect();
  await ctx.waitFor(() => (box(".acpmux-cloud-hint")?.height ?? 0) > 20);
  const strip = box(".acpmux-cloud-hint")!;
  const card = box('[data-testid="stage-composer-card"]')!;
  if (Math.abs(strip.left - card.left) > 1 || Math.abs(strip.right - card.right) > 1)
    throw new Error(`the hint spans ${strip.left}-${strip.right}, the composer ${card.left}-${card.right}`);
  if (strip.height > 34) throw new Error(`the hint is ${strip.height}px tall: more than one line`);
  const setUp = box('[data-testid="cloud-github-hint-setup"]')!;
  const close = box('[data-testid="cloud-github-hint-close"]')!;
  if (setUp.height < 24 || close.width < 24 || close.right > strip.right || setUp.left < strip.left)
    throw new Error("the hint's buttons lost their size or left the strip");
  const middle = strip.top + strip.height / 2;
  for (const button of [setUp, close])
    if (Math.abs(button.top + button.height / 2 - middle) > 1)
      throw new Error("a hint button is off the strip's middle");
  if (!ctx.document.querySelector(".acpmux-cloud-hint-icon svg")) throw new Error("the hint draws no mark");
};

export default componentEntry<Props>({
  id: "agent-pane.cloud-github-hint",
  title: "Cloud GitHub setup strip",
  area: "Agent pane",
  covers: ["agent-session/acpmux/CloudGitHubHint.tsx#CloudGitHubHint"],
  pane: true,
  load: () => Promise.resolve(Stage),
  widths: { narrow: 360, normal: 640, wide: 900 },
  height: 120,
  variants: {
    default: {
      note: "One-time dismissible inline strip above the composer when Cloud is selected and GitHub is not set up, recommending the cmux GitHub App install.",
      props: base,
    },
    "over-composer": {
      height: 156,
      note: "In a chat pane: the strip matches the composer card's left and right edges at every pane width, switching to a short form in narrow panes while staying on one line.",
      props: { ...base, docked: true },
      play: fitsComposer,
    },
  },
});
