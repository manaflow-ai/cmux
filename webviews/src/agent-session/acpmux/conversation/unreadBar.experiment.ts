// l10n-allow-file: experiment descriptions are gallery (developer tool) text, never shown in the pane.
import { defineExperiment } from "../../../experiments/experiment";

/// The whole unread model of a chat, Chief's and every agent's (unreadBar.ts has each arm's rules).
/// Lawrence, 2026-12-05: "we should have concept of 'new' bar for our chief; make prototypes and show
/// me; think of how to manage scroll here as well". Each arm is one coherent answer to: where the bar
/// sits, what it says, how it goes once read, where the chat opens, and what the Jump to latest
/// button says when messages arrive while the reader is up in the history. Picked live in the app
/// from Cmd-Shift-P ("Unread Bar: ...", the Debug choice `agentPane.debug.unreadBar`).
export const unreadBarLook = defineExperiment({
  id: "unread-bar",
  title: "The unread bar and scroll",
  description:
    "Where a chat's new part starts and how the view moves: the bar's look and words, when it fades, where the chat opens, and the count on Jump to latest for messages that arrive while you read history.",
  arms: {
    quiet: {
      label: "A: Quiet line (pick)",
      description:
        'A thin accent line over the gap where the new part starts, "New" at its end. Opens at the line; fades 3 s after you have seen it in a focused window; a return to a chat left on screen draws it too. Messages that arrive while you read history turn Jump to latest into "3 new messages".',
    },
    labeled: {
      label: "B: Centered label",
      description:
        'Gray hairlines with "NEW" and the time in the middle, as the common team chat apps draw it. Opens at the line; it stays until you leave the chat. Same arrivals count.',
    },
    count: {
      label: "C: Count and time",
      description:
        'An accent line with "3 new messages since 8:02 PM" in the middle. Opens at the latest message with the floating banner to jump up; fades once you have seen it. Same arrivals count.',
    },
    pill: {
      label: "D: Pill only",
      description:
        'No line: a small accent "New" pill at the end of the gap. Opens at the pill; fades 3 s after you have seen it. Same arrivals count.',
    },
    current: {
      label: "E: Today's",
      description:
        'The shipped bar: "157 new messages" on the next Worked for line, lit in the accent. Opens at it, fades after 3 s; a return to a chat left on screen draws nothing; Jump to latest is an arrow only.',
    },
  },
  defaultArm: "quiet",
});

export type UnreadBarArm = keyof typeof unreadBarLook.arms;
