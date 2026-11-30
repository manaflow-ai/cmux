// l10n-allow-file: gallery fixtures (sample prompts and replies), not shipped UI.
// A person's own messages with nothing drawn between them (steers sent right after the prompt) stand the
// turn gap (32) apart, so each bubble's action row sits under it in the gap (Leo, 2026-11-29: "these steered
// messages probably should just have enough space between to have the icons"). The before stuck them together,
// the footer gap (8) apart, with the upper rows beside their bubbles (Leo, 2026-11-27: "potentially we can just
// stick the steered together. not sure tho."). `<html data-own-message-gap>` picks the look
// (transcriptGrid.ts `ownMessagesJoin`); test/steer-group-gap.test.ts holds it.
//
// - `spaced`: shipped. Each message has room for its icons under it.
// - `before`: grouped, the footer gap apart, icons beside the bubbles.
import { agentPaneEntry } from "../../../gallery/format";
import { activity, assistant, chat, summary, tool, user } from "../../../gallery/fixtures/acpmux";

const rows = () => [
  user("Fix the session list ordering", 3, { seq: 1 }),
  user("newest first", 2.9, { steer: "landed" }),
  user("and keep pinned ones on top", 2.8, { steer: "landed" }),
  activity([tool("Read SessionList.tsx", "read", "completed")], 2.6),
  assistant("Sorted the list newest first, with pinned sessions kept above the rest.", 2),
  summary(1.9, { status: "completed" }),
];

export default agentPaneEntry({
  id: "agent-pane.steer-group",
  title: "A person's adjacent messages keep room for their icons",
  area: "Agent pane",
  height: 520,
  covers: ["agent-session/acpmux/transcriptGrid.ts#transcriptGap", "agent-session/acpmux/transcript/rowFrames.tsx"],
  variants: {
    spaced: {
      note: "Shipped: the prompt and the steers sent right after it stand the turn gap (32) apart, each one's icons in the gap under it.",
      snapshot: chat(rows(), { title: "Session list" }),
    },
    before: {
      note: "Before: one group, the footer gap (8) apart, the upper icons beside their bubbles.",
      snapshot: chat(rows(), { title: "Session list" }),
      documentAttributes: { "own-message-gap": "group" },
    },
  },
});
