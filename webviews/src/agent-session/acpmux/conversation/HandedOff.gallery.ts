// l10n-allow-file: gallery fixtures (sample chats and device names), not shipped UI.
// A moved chat's "Handed off to …" divider (conversation/handoff.ts, rows/NoticeRow.tsx `handoff`):
// one quiet line where the move happened, from the chat's durable `transferred_in` record (Leo,
// 2026-12-01: "thsi is the handoff state we need"). The words are the English notice.handedOff*
// strings: strings are not loaded when a gallery file is. Device names are made up.
import { agentPaneEntry, type AgentPaneVariant } from "../../../gallery/format";
import { assistant, chat, row, summary, user } from "../../../gallery/fixtures/acpmux";

const before = [
  user("Add a retry with backoff to the uploader and keep the tests green.", 40),
  assistant("Added exponential backoff (3 tries, 200 ms base) and a test for the third failure.", 39.5),
  summary(39.4, { status: "completed", durationMs: 41_000, toolCount: 9 }),
];
const inCloud = [
  user("Run the whole suite while I'm away.", 20),
  assistant("All 412 tests pass on the Cloud machine; nothing changed in the uploader.", 19.5),
  summary(19.4, { status: "completed", durationMs: 96_000, toolCount: 3 }),
];
const backHome = [
  user("Open a pull request for it.", 8),
  assistant("Opened the pull request from the same branch; the commit came back with the chat.", 7.5),
  summary(7.4, { status: "completed", durationMs: 12_000, toolCount: 2 }),
];

const divider = (at: number, text: string) => row("notice", at, { text, handoff: true });

const variants: Record<string, AgentPaneVariant> = {
  cloud: {
    note: "Moved to Cloud: one quiet line where the move happened; the turns below ran there.",
    snapshot: chat([...before, divider(21, "Handed off to Cloud"), ...inCloud]),
  },
  device: {
    note: "Brought back to the person's Mac: the line names the device it landed on.",
    snapshot: chat([...before, divider(9, "Handed off to Lena's MacBook Pro"), ...backHome]),
  },
  "there-and-back": {
    note: "Moved to Cloud and back: each move keeps its own line, in order.",
    snapshot: chat([
      ...before,
      divider(21, "Handed off to Cloud"),
      ...inCloud,
      divider(9, "Handed off to Lena's MacBook Pro"),
      ...backHome,
    ]),
  },
  "long-name": {
    note: "A long device name is cut with an ellipsis; the hairlines keep their minimum on both sides.",
    snapshot: chat([
      ...before,
      divider(9, "Handed off to Lena's MacBook Pro (16-inch, 2026) in the studio upstairs by the window"),
      ...backHome,
    ]),
  },
  older: {
    note: 'A move recorded by an older cmux names no device: "Handed off here".',
    snapshot: chat([...before, divider(21, "Handed off here"), ...inCloud]),
  },
};

export default agentPaneEntry({
  id: "agent-pane.handed-off",
  title: "Handed off",
  area: "Agent pane",
  height: 560,
  widths: { narrow: 420, normal: 760, wide: 900 },
  covers: ["agent-session/acpmux/rows/NoticeRow.tsx#NoticeRow"],
  variants,
});
