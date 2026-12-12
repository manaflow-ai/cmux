// l10n-allow-file: debug fixture messages, not shipped UI.
// A reply that sends a screen recording the agent just made, for `debug.agent_pane seed_rows` with
// `fixture: "video"`: a capture shows the recording inline, with its first frame and length, and plays it
// (scripts/cmux-next/media/tours/chat-local-video.json). Lawrence, 2026-12-05: "like if the agent sends me
// a video". The tour writes the file at VIDEO_FIXTURE_PATH before it seeds.
import type { AcpmuxRow } from "./model";

export const VIDEO_FIXTURE_PATH = "/tmp/cmux-record/sidebar-fix.mp4";

export function videoRows(at: number): AcpmuxRow[] {
  return [
    { id: "video-ask", version: 1, at, kind: "user", text: "Record the sidebar fix and send it to me" },
    {
      id: "video-reply",
      version: 1,
      at: at + 3_000,
      kind: "assistant",
      text: `I recorded the sidebar fix:\n\n${VIDEO_FIXTURE_PATH}\n\nThe sidebar keeps its width when a tab closes.`,
    },
    { id: "video-summary", version: 1, at: at + 3_000, kind: "turnSummary", durationMs: 3_000, toolCount: 0 },
  ] as AcpmuxRow[];
}
