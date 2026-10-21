// l10n-allow-file: gallery fixtures (sample prompts and versions), not shipped UI.
// The receipt a chat gets where it moved to a new agent CLI version (HarnessUpdatedNote.tsx): one
// update for every chat, a quiet "Updated to 2.1.305" row instead of a prompt in each one; a chat
// mid-turn moves when the turn ends; with restarting after updates off, the version is installed
// and the chat's notice line offers Restart Chat.
import { agentPaneEntry } from "../../../gallery/format";
import { assistant, chat, row, summary, user } from "../../../gallery/fixtures/acpmux";
import type { AcpmuxHarnessUpdated } from "../model";

const moved = (when: AcpmuxHarnessUpdated["when"]) => ({
  harnessUpdated: { name: "Claude Code", from: "2.1.303", to: "2.1.305", when },
});

export default agentPaneEntry({
  id: "agent-pane.harness-updated-note",
  title: "Agent CLI update receipt",
  area: "Agent pane",
  height: 300,
  covers: ["agent-session/acpmux/conversation/HarnessUpdatedNote.tsx#HarnessUpdatedNote"],
  variants: {
    receipt: {
      note: "Claude Code updated; the idle chat restarted on 2.1.305 in place and says so in one line.",
      snapshot: chat([
        user("Summarize the failing tests", 6),
        assistant("Two tests fail on the new parser; both expect the old error text.", 5),
        summary(5, { status: "completed", durationMs: 9_000, toolCount: 1 }),
        row("harnessUpdated", 3, moved("now")),
      ]),
    },
    "after-turn": {
      note: "The update landed while the chat worked; it moves to the new version when the turn ends.",
      snapshot: chat([user("Run the full suite", 4), row("harnessUpdated", 2, moved("after-turn"))]),
    },
    "setting-off": {
      note: "Restart Chats Automatically After an Agent Update is off: the version is installed and the chat offers Restart Chat.",
      snapshot: chat([
        user("Keep going", 4),
        assistant("Done with the rename.", 3),
        summary(3, { status: "completed", durationMs: 4_000, toolCount: 0 }),
        row("harnessUpdated", 2, moved("manual")),
      ]),
    },
  },
});
