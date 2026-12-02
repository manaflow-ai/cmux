// l10n-allow-file: public-safe gallery fixtures.
// Lawrence, 2026-12-01 (CMUX-1143): "we need annotations reply like how chatgpt/codex app does it".
// Comment beside Reply over a selection, its comment field, and the composer's numbered
// annotations card with its "N annotations" chip (annotations.ts, AnnotationsCard.tsx).
import { agentPaneEntry } from "../../../gallery/format";
import { assistant, chat, summary, user } from "../../../gallery/fixtures/acpmux";
import type { PlayContext } from "../../../gallery/play";
import { addAnnotation } from "./annotations";

const PHRASE = "retry only on 429 and 503";
const rows = [
  user("How should the fetch helper handle a failed request?", 6, { id: "gallery-note-prompt" }),
  assistant(
    `I'd ${PHRASE}, with a jittered backoff that starts at 250 ms and caps at 4 s.\n\nEvery other status fails at once, so a bad token or a 404 shows up in the first call instead of after a minute of retries.`,
    5.9,
    { id: "gallery-note-answer" },
  ),
  summary(5.9, { id: "gallery-note-summary", status: "completed" }),
];

async function selectPhrase(ctx: PlayContext) {
  const doc = ctx.document;
  await ctx.waitFor(() => doc.querySelector('[data-row-id="gallery-note-answer"] .cv-md'));
  const body = doc.querySelector('[data-row-id="gallery-note-answer"] .cv-md')!;
  const walker = doc.createTreeWalker(body, 4);
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    const at = node.textContent?.indexOf(PHRASE) ?? -1;
    if (at < 0) continue;
    doc.getSelection()!.setBaseAndExtent(node, at, node, at + PHRASE.length);
    break;
  }
  doc.dispatchEvent(new doc.defaultView!.PointerEvent("pointerup", { bubbles: true }));
  await ctx.waitFor(() => doc.querySelector(".cv-selection-comment"));
}

async function withCard(ctx: PlayContext) {
  await ctx.waitFor(() => ctx.document.querySelector(".acpmux-composer, form"));
  addAnnotation(PHRASE, "Why not 502 and 504 too?");
  addAnnotation("caps at 4 s", "Make the cap configurable.");
  await ctx.waitFor(() => ctx.document.querySelector(".cv-annotations"));
}

export default agentPaneEntry({
  id: "agent-pane.annotations",
  title: "Annotations: comments on parts of a reply",
  area: "Agent pane",
  height: 640,
  widths: { narrow: 400, normal: 760 },
  covers: [
    "agent-session/acpmux/conversation/AnnotationsCard.tsx",
    "agent-session/acpmux/conversation/annotations.ts",
  ],
  variants: {
    "comment-chip": {
      note: "Selecting reply text shows Comment beside Reply.",
      snapshot: chat(rows),
      play: selectPhrase,
    },
    "comment-field": {
      note: "Comment turns into a field for the comment; Add or Return keeps it.",
      snapshot: chat(rows),
      play: async (ctx: PlayContext) => {
        await selectPhrase(ctx);
        ctx.document.querySelector<HTMLButtonElement>(".cv-selection-comment")!.click();
        await ctx.waitFor(() => ctx.document.querySelector(".cv-annotation-form"));
      },
    },
    card: {
      note: "Two annotations over the composer, numbered, each with its selected text, comment, edit and delete; the chip folds the card.",
      snapshot: chat(rows),
      play: withCard,
    },
  },
});
