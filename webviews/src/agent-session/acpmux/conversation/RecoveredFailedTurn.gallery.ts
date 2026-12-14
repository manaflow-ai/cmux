// l10n-allow-file: gallery fixtures (sample prompts and agent errors), not shipped UI.
// A failed turn that said nothing, after the chat went on (Leo, 2026-11-30, ask-8789813421): its error
// card goes (#48434), and with it the row under it, so no lone Fork glyph holds a line open.
import { agentPaneEntry } from "../../../gallery/format";
import { assistant, chat, summary, user } from "../../../gallery/fixtures/acpmux";

const error = "API Error: 529 Overloaded";

export default agentPaneEntry({
  id: "agent-pane.recovered-failed-turn",
  title: "Failed turn after the chat went on",
  area: "Agent pane",
  height: 320,
  covers: ["agent-session/acpmux/conversation/TurnRows.tsx#TurnFooter"],
  keywords: ["error", "failure", "recovered", "fork", "footer", "empty row"],
  variants: {
    "said-nothing": {
      note: "The failed turn wrote nothing and the next turn finished: its card and its footer row are gone, no space held.",
      snapshot: chat([
        user("Run the sidebar tests", 6),
        summary(5.9, { status: "failed", durationMs: 4_000, toolCount: 0, error }),
        user("Try again", 4),
        assistant("The sidebar tests pass now.", 3.5),
        summary(3.4, { status: "completed", durationMs: 30_000, toolCount: 0 }),
      ]),
    },
    "answering-again": {
      height: 640,
      note: "The chat went on and the agent answers again, its turn still running: the failure's card is already gone (Lawrence, 2026-12-07).",
      snapshot: chat(
        [
          user("Run the sidebar tests", 6),
          assistant("Running the sidebar tests first.", 5.95),
          summary(5.9, { status: "failed", durationMs: 4_000, toolCount: 0, error }),
          user("Try again", 4),
          assistant("Resuming: the sidebar suite runs now.", 3.5),
        ],
        { isWorking: true },
      ),
    },
    "said-something": {
      note: "The failed turn wrote half an answer: its card goes, its row stays with Copy.",
      snapshot: chat([
        user("Run the sidebar tests", 6),
        assistant("Running the sidebar tests first.", 5.95),
        summary(5.9, { status: "failed", durationMs: 4_000, toolCount: 0, error }),
        user("Try again", 4),
        assistant("The sidebar tests pass now.", 3.5),
        summary(3.4, { status: "completed", durationMs: 30_000, toolCount: 0 }),
      ]),
    },
  },
});
