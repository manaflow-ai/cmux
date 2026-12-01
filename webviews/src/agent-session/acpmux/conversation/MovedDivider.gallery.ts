// l10n-allow-file: gallery fixtures (sample prompts and acpmux's move lines), not shipped UI.
// A chat moved to another machine (MovedDivider.tsx): the divider acpmux's `moved` line draws
// between the turns. Leo, 2026-12-01, of a chat split by a centered "Handed off to cloud" rule:
// "thsi is the handoff state we need".
import { agentPaneEntry } from "../../../gallery/format";
import { assistant, chat, row, summary, user } from "../../../gallery/fixtures/acpmux";

export default agentPaneEntry({
  id: "agent-pane.moved-divider",
  title: "Moved to another machine",
  area: "Agent pane",
  height: 360,
  covers: ["agent-session/acpmux/conversation/MovedDivider.tsx"],
  variants: {
    "to-cloud": {
      note: "The person moved the chat to Cloud from the place menu; the next turn runs there.",
      snapshot: chat([
        user("hello", 6),
        assistant("Hi. What would you like to work on?", 6),
        summary(6, { status: "completed", durationMs: 2_000, toolCount: 0 }),
        row("moved", 5, { moved: { text: "Moved to Cloud", to: "Cloud" } }),
        user("where are we", 4),
        assistant("We're in /workspace on a Cloud machine, not on your Mac.", 4),
        summary(4, { status: "completed", durationMs: 9_000, toolCount: 1 }),
      ]),
    },
    "to-cloud-why": {
      note: "Auto moved the chat to Cloud when the Mac went to sleep; the line says why.",
      snapshot: chat([
        user("Run the full test suite", 6),
        assistant("Started the suite; it takes a while.", 6),
        row("moved", 5, { moved: { text: "Moved to Cloud · Mac went to sleep", to: "Cloud" } }),
        assistant("The suite finished on the Cloud machine: 412 passed.", 3),
        summary(3, { status: "completed", durationMs: 41_000, toolCount: 2 }),
      ]),
    },
    "to-machine": {
      note: "Undo moved the chat back to the Mac it came from.",
      snapshot: chat([
        user("where are we", 6),
        assistant("On a Cloud machine.", 6),
        row("moved", 5, { moved: { text: "Moved to cosmic-gray", to: "cosmic-gray" } }),
        user("and now", 4),
        assistant("Back on your Mac.", 4),
      ]),
    },
    failed: {
      note: "The move did not happen; the line says why, in the failure colour, and the chat stays.",
      snapshot: chat([
        user("move this to cloud", 6),
        row("moved", 5, {
          moved: { text: "Couldn't move to Cloud · no Cloud machine started", to: "Cloud", failed: true },
        }),
        assistant("Still on your Mac.", 4),
      ]),
    },
  },
});
