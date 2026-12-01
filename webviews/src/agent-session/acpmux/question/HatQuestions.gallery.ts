// l10n-allow-file: gallery fixtures, not shipped UI.
// The agent's questions in the composer hat (HatQuestions.tsx) over a stand-in composer: three wait,
// the pager steps through them, a click answers one, and a typed reply withdraws the chat's own
// question. Three arms (hatQuestions.experiment.ts; view Compare arms): the band (shipped), one line,
// a chip that opens into the band. Leo, 2026-11-07: "the composer hat can become a dual thing where
// you can go through it and, like, click left and right through things and be able to answer things
// as they come".
// Its × (Leo, 2026-11-11: "there's no close button :("): three ways to show it, all with Escape.
// Shipped: on hover, in a room it keeps at rest (dismiss-hover). Compared: always shown
// (dismiss-always), and over the band's corner in no room of its own (dismiss-corner), which covers
// the pager and is why the × keeps a room.
import { componentEntry } from "../../../gallery/format";
import type { PlayContext } from "../../../gallery/play";
import { hatQuestionsLook } from "../../../chat/transcript/question/hatQuestions.experiment";

type Props = {
  count?: number;
  look?: "band" | "line" | "chip";
  child?: boolean;
  replyLook?: "below" | "inline" | "reveal";
  refuse?: boolean;
  dismissLook?: "hover" | "always" | "corner";
  first?: "child";
  ask?: "long" | "short";
  pagerLook?: "before" | "gap" | "roomy";
};

// The whole ask (Leo, 2026-11-11, on a coordinator's [irreversible] deploy ask cut mid-word): More
// opens who asks, the question and the line under it together, and the answers keep their order.
const wholeAskPlay = async (ctx: PlayContext) => {
  await ctx.click({ selector: ".acpmux-hat-questions__more" });
  await ctx.waitFor(() => Boolean(ctx.document.querySelector(".acpmux-hat-questions__question[data-whole]")));
};

const prompt = (ctx: PlayContext) => ctx.document.querySelector(".acpmux-hat-questions__prompt")?.textContent ?? "";
const position = (ctx: PlayContext) => ctx.document.querySelector(".acpmux-hat-questions__position")?.textContent ?? "";

export const hatQuestionsScript = [
  {
    name: "three questions wait: the hat shows the first, 1 of 3",
    run: async (ctx: PlayContext) => {
      await ctx.waitFor(() => position(ctx).startsWith("1"));
    },
  },
  {
    name: "right steps to the tagged ask",
    run: async (ctx: PlayContext) => {
      await ctx.click({ selector: '.acpmux-hat-questions__step:not([data-step="previous"])' });
      await ctx.waitFor(() => prompt(ctx).startsWith("Can you create"));
    },
  },
  {
    name: "a click on Yes answers it, and the hat shows what is left",
    run: async (ctx: PlayContext) => {
      await ctx.click({ selector: ".acpmux-hat-questions__answer" });
      await ctx.waitFor(() => !prompt(ctx).startsWith("Can you create"));
    },
  },
  {
    name: "the × puts the shown question away",
    run: async (ctx: PlayContext) => {
      const before = prompt(ctx);
      await ctx.click({ selector: ".acpmux-hat-questions__dismiss" });
      await ctx.waitFor(() => prompt(ctx) !== before);
    },
  },
  {
    name: "a reply typed in the composer withdraws the chat's own question",
    run: async (ctx: PlayContext) => {
      await ctx.type("Use passkeys, and keep API keys for the CLI", { selector: "[data-stage-composer]" });
      await ctx.press("Enter");
      await ctx.waitFor(() => !prompt(ctx).startsWith("Which auth"));
    },
  },
];

// A started chat's question answered in the hat (Leo, 2026-11-10: "this is unusable to respond to i
// necessarily have to open... this is bad ui"): More shows the whole question, then a typed answer
// goes with Send and the question leaves.
const childPlay = async (ctx: PlayContext) => {
  await ctx.click({ selector: ".acpmux-hat-questions__more" });
  await ctx.waitFor(() => Boolean(ctx.document.querySelector(".acpmux-hat-questions__prompt[data-whole]")));
  const reveal = ctx.document.querySelector(".acpmux-hat-questions__reply") === null;
  if (reveal) await ctx.click({ selector: ".acpmux-hat-questions__quiet" });
  await ctx.type("Remove the older one only", { selector: ".acpmux-hat-questions__field" });
  await ctx.click({ selector: ".acpmux-hat-questions__send" });
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-hat-questions__prompt") === null);
};

export default componentEntry<Props>({
  id: "agent-pane.hat-questions",
  title: "Composer hat: the agent's questions",
  area: "Agent pane",
  covers: ["agent-session/acpmux/question/HatQuestions.tsx"],
  load: () => import("../../../gallery/fixtures/HatQuestionsStage").then((module) => module.HatQuestionsStage),
  pane: true,
  // Tall enough for the dock (`.acpmux-dock` max-height leaves the transcript 140 px) to hold the
  // band whole: at 300 the band was clipped under the composer.
  height: 520,
  experiment: { definition: hatQuestionsLook, script: hatQuestionsScript },
  variants: {
    one: {
      note: "One question: the yellow mark, its tag, the question, its answers as buttons and Type an answer. No pager.",
      props: { count: 1 },
    },
    three: {
      note: "Three wait: the pager reads 1 of 3, and left and right step through them.",
      props: {},
    },
    // Leo, 2026-11-27: "these chevrons are too close dont we have any guidelines for these yet?"
    // The pager's spacing (docs/cmux-next/ui-guidelines.md; `<html data-pager-look>`), each with three waiting.
    "pager-before": {
      note: "Before: 20 px steps touching the count; each chevron's 12 px box stands 4 px from 1 of 3. Too close.",
      props: { pagerLook: "before" },
    },
    "pager-gap": {
      note: "20 px steps with a 4 px gap: 8 px from chevron to count, the guideline's floor, on a target under 24.",
      props: { pagerLook: "gap" },
    },
    "pager-shipped": {
      note: "Shipped: 24 px steps (the compact control) with a 4 px gap: 10 px from chevron to count, as the version switcher's capsule reads, and the head row keeps its height.",
      props: {},
    },
    "pager-roomy": {
      note: "24 px steps with an 8 px gap: 14 px; the chevrons drift from the count and the pager reads as three things.",
      props: { pagerLook: "roomy" },
    },
    line: {
      note: "The one-line arm: the question cut to the room left, its answers at the line's end.",
      props: { look: "line" },
    },
    chip: {
      note: "The chip arm, folded: the yellow mark and 1 of 3, centred over the composer.",
      props: { look: "chip" },
    },
    "started-chat": {
      note: "Picked. A started chat's question answered in place: who asks and what about on the first line, the whole question under it (two lines, then More), its choices with the recommended one marked, and a reply field with Send on its own line under them. Open Chat stays for the rest.",
      props: { child: true, replyLook: "below" },
    },
    "started-chat-inline": {
      note: "The reply field at the end of the choices' line: one line shorter, but the field gets what the choices leave, and wraps under them on a narrow pane.",
      props: { child: true, replyLook: "inline" },
    },
    "started-chat-reveal": {
      note: "The reply field behind a quiet Reply button: the shortest band, one more click to type an answer.",
      props: { child: true, replyLook: "reveal" },
    },
    "started-chat-refused": {
      note: "The host refused the answer (another computer's chat, a click too old): the band says so and takes input again.",
      props: { child: true, replyLook: "below", refuse: true },
      play: async (ctx) => {
        await ctx.click({ selector: ".acpmux-hat-questions__answer" });
        await ctx.waitFor(() => Boolean(ctx.document.querySelector(".acpmux-hat-questions__failed")));
      },
    },
    "started-chat-play": {
      note: "More shows the whole question; a typed answer goes with Send, and the question leaves the hat.",
      props: { child: true, replyLook: "below" },
      play: childPlay,
    },
    "dismiss-hover": {
      note: "Shipped: a started chat's question, its name on a line of its own and the question under it, and the × at the head's end, faded in on hover or focus in a room it keeps at rest, so nothing moves. Escape puts it away too.",
      props: { first: "child" },
    },
    "dismiss-always": {
      note: "The × always shown, in the same room: findable at a glance, one more mark at rest.",
      props: { first: "child", dismissLook: "always" },
    },
    "dismiss-corner": {
      note: "The × over the band's top corner, in no room of its own: it sits on the pager and the text runs under it. Rejected.",
      props: { first: "child", dismissLook: "corner" },
    },
    "whole-ask": {
      note: "A long deploy ask at rest: who asks cut to the head's room, two lines of the question, the line under it cut, and More offered because some of it is cut.",
      props: { ask: "long" },
    },
    "whole-ask-open": {
      note: "Picked. More opened: who asks, the whole question and the whole line under it wrap at word breaks, and the answers stay under them in their order.",
      props: { ask: "long" },
      play: wholeAskPlay,
    },
    "whole-ask-short": {
      note: "A short deploy ask: nothing is cut, so no More.",
      props: { ask: "short" },
    },
    play: {
      note: "Step to the tagged ask, answer it with a click, then type a reply that withdraws the chat's own question.",
      props: {},
      play: async (ctx) => {
        for (const step of hatQuestionsScript) await step.run(ctx);
      },
    },
  },
});
