// l10n-allow-file: gallery fixtures, not shipped UI.
// The agent's own wrap-up call (wrapUp.ts, acpmux's `wrap_up` tool) as the next-step box at the end
// of a turn that leaves a decision: one question with one or two answers. The call's recap is not
// drawn: the agent writes it in its answer, above the box. A recap alone draws no box.
import { componentEntry } from "../../../gallery/format";
import { chosenAnswer } from "./nextStepAsk";
import { NextStepCard } from "./NextStepCard";
import { wrapUpAsk } from "./wrapUp";

type Props = { input: Record<string, unknown>; reply?: string };

const PROSE =
  "Done. Product images now have a width and height, and the grid reserves a 4:5 box while they load. All 14 tests pass.";
const RECAP = "The grid reserves its space now.";
const CHOICES = { recap: RECAP, ask: "Should I open a PR for this?", actions: ["Yes, open PR", "Not now"] };
const YES_NO = { recap: RECAP, ask: "Should I also fix the same shift on the cart page?" };

function WrapUpInPane({ input, reply }: Props) {
  const ask = wrapUpAsk({
    title: "mcp__acpmux__wrap_up",
    status: "completed",
    inputSummary: JSON.stringify(input),
  } as Parameters<typeof wrapUpAsk>[0])!;
  return (
    <div
      className="acpmux-shell acpmux-next-step-gallery"
      style={{ flexDirection: "column", justifyContent: "flex-end", gap: 12, padding: 16 }}
    >
      <p style={{ margin: 0, color: "var(--agent-text)" }}>{PROSE}</p>
      <NextStepCard
        ask={ask}
        answer={reply === undefined ? undefined : chosenAnswer(ask, reply)}
        onAnswer={() => Promise.resolve()}
        registerKey={() => () => undefined}
      />
    </div>
  );
}

const variant = (input: Record<string, unknown>, reply: string | undefined, note: string) => ({
  note,
  props: { input, reply },
});

export default componentEntry({
  id: "agent-pane.next-step-wrap-up",
  title: "Agent pane: the agent's wrap-up box at the end of a turn",
  area: "Agent pane",
  pane: true,
  height: 320,
  widths: { narrow: 420, normal: 640, wide: 820 },
  anchors: [{ selector: ".acpmux-next-step" }],
  covers: ["agent-session/acpmux/conversation/NextStepCard.tsx#NextStepCard"],
  styles: () => Promise.all([import("../styles.css"), import("./NextStepCard.gallery.css")]),
  load: async () => WrapUpInPane,
  variants: {
    "box-choices": variant(CHOICES, undefined, "The question and two answers, under the answer."),
    "box-yes-no": variant(YES_NO, undefined, "A question with no answers gets Yes and Not now."),
    "box-answered": variant(CHOICES, "Yes, open PR", "Answered: the question and the answer."),
  },
});
