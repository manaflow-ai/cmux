// l10n-allow-file: gallery fixtures (sample prompts, tool titles and errors), not shipped UI.
// A turn that failed mid-work, then the chat went on. Leo, 2026-12-01 (ask-0242614a7c): "these errant
// fork buttons need to go. i assume errors occured in teh middle, and then they expired, but the space
// reserved for them and the fork buttons shold also leav eif they expired." `live`: the error card and
// its footer while the failure is the chat's last turn. `expired`: a later turn finished, so the card
// went (turns.ts markRecovered) and its footer with it: no Fork left standing, no line kept
// (turns.ts isEmptyFooter); pointed at, the turn's Copy, Fork and Pin show over its gap.
import { agentPaneEntry } from "../../gallery/format";
import { activity, assistant, chat, summary, tool, user } from "../../gallery/fixtures/acpmux";

const ERROR = "stream timed out";

const failedTurn = [
  user("Rename the session store's fields and update the callers.", 9),
  activity(
    [
      tool("Read src/store/session.ts", "read", "completed"),
      tool("Edit src/store/session.ts", "edit", "completed"),
      tool("Search callers of sessionState", "search", "completed"),
    ],
    8,
  ),
  summary(8, { status: "failed", error: ERROR, toolCount: 3 }),
];

export default agentPaneEntry({
  id: "agent-pane.expired-failure-footer",
  title: "A mid-turn failure after the chat went on",
  area: "Agent pane",
  height: 480,
  covers: ["agent-session/acpmux/conversation/TurnRows.tsx#TurnFooter", "agent-session/acpmux/conversation/turns.ts"],
  variants: {
    live: {
      note: "The failure is the chat's last turn: its card, and its footer line (Copy, Retry, Fork) shown at rest.",
      snapshot: chat(failedTurn),
    },
    expired: {
      note: "The pick: a later turn finished, the card expired, and the failed turn's footer went with it: no lone Fork, no reserved line.",
      snapshot: chat([
        ...failedTurn,
        user("Continue.", 4),
        assistant("Renamed the fields and updated the 6 callers.", 3),
        summary(3),
      ]),
    },
  },
});
