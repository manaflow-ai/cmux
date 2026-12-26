// l10n-allow-file: gallery fixtures (sample prompts and replies), not shipped UI.
// The chat's loading states, held for as long as a shot takes. A warm reload answers the pane at once, so a
// capture of a loading-state change never saw the loading mark and had to patch the product by hand to hold it
// (2026-12-16). Here each state is a request that never answers (`pendingCalls`, gallery/frame/agentPane.ts)
// or a snapshot still reading its rows, so the UI preview worker pictures a change to these files on its own.
import { agentPaneEntry } from "../../gallery/format";
import { assistant, chat, user } from "../../gallery/fixtures/acpmux";
import type { PlayContext } from "../../gallery/play";

/// The pane's ring, once its beat (paneLoadingTiming.ts, 600 ms) has passed: the state the scene is for.
const SPINNER = ".acpmux-pane-mark .acpmux-pane-spinner";
const ringShows = async (ctx: PlayContext) => {
  await ctx.waitFor(() => ctx.document.querySelector(SPINNER), { capMs: 5_000 });
};

const rows = [
  user("The settings page takes a while to open after a relaunch. Can you see why?", 12),
  assistant("It reads every saved chat before drawing. I made it draw first and read the chats after.", 10),
];

/// A chat with turns whose rows are not read yet. Its summary counts the turns: a chat that counts none is a new
/// chat, which draws the empty state (emptyStateModel.ts `isNewChat`), never the transcript's mark.
function stillReading() {
  const snapshot = chat([]);
  return { ...snapshot, summary: { ...snapshot.summary!, turnCount: 2 } };
}

export default agentPaneEntry({
  id: "agent-pane.chat-loading",
  title: "Chat loading",
  area: "Agent pane",
  height: 420,
  covers: [
    "agent-session/acpmux/PaneLoadingMark.tsx#PaneLoadingMark",
    "agent-session/acpmux/PaneMark.tsx#PaneMark",
    "agent-session/acpmux/PaneMark.tsx#PaneSpinner",
    "agent-session/acpmux/paneMarkGeometry.ts",
    "agent-session/acpmux/paneLoadingTiming.ts",
    "agent-session/acpmux/transcript/transcriptLoading.ts",
  ],
  variants: {
    connecting: {
      note: "The page is still connecting: the host never answers `ready`, so the pane shows its loading mark and holds it.",
      pendingCalls: ["ready"],
      snapshot: chat([]),
      play: ringShows,
    },
    reading: {
      note: "The chat is open but still reading its rows: the transcript's loading mark, held while the read is out.",
      // No `chatRead`: acpmux has not said the read is over (transcriptLoading.ts).
      snapshot: stillReading(),
      play: ringShows,
    },
    loaded: {
      note: "The same chat once its rows are read: no loading mark.",
      snapshot: chat(rows, { chatRead: true, chatAttached: true }),
    },
  },
});
