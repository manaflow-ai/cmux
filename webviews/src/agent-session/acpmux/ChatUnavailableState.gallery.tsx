// l10n-allow-file: public-safe gallery fixtures, not shipped copy.
import { componentEntry } from "../../gallery/format";
import type { ComponentProps } from "react";
import type { ChatUnavailableState } from "./ChatUnavailableState";
const base = {
  machine: "Demo machine",
  session: "example-chat-001",
  onRemove() {},
  onReconnect() {},
  onResume() {},
  onClose() {},
  onResumeMachine() {},
  // The settled look; `paused-quick` shows the first 1.5 s (afterDelay.ts).
  noteDelayMs: 0,
};
export default componentEntry<ComponentProps<typeof ChatUnavailableState>>({
  id: "agent-pane.cloud-chat-recovery",
  title: "Cloud chat recovery",
  area: "Agent pane",
  pane: true,
  covers: ["agent-session/acpmux/ChatUnavailableState.tsx#ChatUnavailableState"],
  styles: () => import("./styles.css"),
  load: () => import("./ChatUnavailableState").then((m) => m.ChatUnavailableState),
  widths: { narrow: 400, normal: 620, wide: 760 },
  height: 420,
  variants: {
    before: {
      note: "Offline: Reconnecting… with when it was last seen. The pane reads the machines and the chat list again on its own, so there is no Reconnect button (Leo, 2026-11-22).",
      props: { ...base, unavailable: { reason: "offline", machine: "Demo machine" } },
    },
    "offline-machine-stopped": {
      note: 'Offline for a reason acpmux named (Leo, 2026-11-28: "surface concrete failure reasons instead of a blank screen"): the title says the machine is stopped, not a bare Offline.',
      props: { ...base, unavailable: { reason: "offline", machine: "Demo machine", why: "machineStopped" } },
    },
    "offline-disk-full-line": {
      note: "The same named reason as the line over the chat's kept transcript: the rows stay, the line says why the machine is down.",
      props: {
        ...base,
        line: true,
        unavailable: {
          reason: "offline",
          machine: "Demo machine",
          lastSeen: Date.now() - 2 * 3_600_000,
          why: "diskFull",
        },
      },
    },
    "offline-sign-in": {
      note: "A machine that refused this Mac's sign-in says Sign in again, not Offline.",
      props: { ...base, unavailable: { reason: "offline", machine: "Demo machine", why: "authFailed" } },
    },
    paused: {
      note: "Selected: same quiet card, with the precise Resume machine action.",
      props: { ...base, unavailable: { reason: "paused", machine: "Demo machine" } },
    },
    resuming: {
      note: "The action stays visible but disabled while resuming.",
      props: {
        ...base,
        unavailable: { reason: "paused", machine: "Demo machine" },
        resuming: true,
      },
    },
    "paused-quick": {
      note: "Paused for under 1.5 s (the machine may already be waking): nothing, in the loading layout, so a quick wake never flashes a card.",
      props: { ...base, noteDelayMs: 3_600_000, unavailable: { reason: "paused", machine: "Demo machine" } },
    },
    "slow-resume": {
      note: "Resuming past 1.5 s: the spinner fades into its slot; nothing else moves.",
      props: {
        ...base,
        unavailable: { reason: "paused", machine: "Demo machine" },
        resuming: true,
      },
    },
    "resume-long": {
      note: "Resuming past a minute: one line says it is taking longer than usual, Resume machine works again, and Resume from Transcript stays; the reads go on.",
      props: {
        ...base,
        unavailable: { reason: "paused", machine: "Demo machine" },
        resuming: true,
        resumeLong: true,
      },
    },
    "resume-long-line": {
      note: "The same long resume as a line over the chat's last-read rows.",
      props: {
        ...base,
        line: true,
        unavailable: { reason: "paused", machine: "Demo machine" },
        resuming: true,
        resumeLong: true,
      },
    },
    "resume-long-no-transcript": {
      note: "A long resume on a tab with no transcript action: Resume machine and Close Tab only.",
      props: {
        ...base,
        onResume: undefined,
        unavailable: { reason: "paused", machine: "Demo machine" },
        resuming: true,
        resumeLong: true,
      },
    },
    "resume-failed": {
      note: "The resume ran out: one plain line says so, Resume machine is back, and the card stays calm.",
      props: {
        ...base,
        unavailable: { reason: "paused", machine: "Demo machine" },
        error: "The machine did not reconnect. Try resuming it again.",
      },
    },
    deleted: {
      note: "Deletion is explicit; saved transcript recovery remains available.",
      props: { ...base, unavailable: { reason: "machineDeleted", machine: "Demo machine" } },
    },
    "session-gone": {
      note: "A tab whose id is no chat's here and names more than one chat: it says the session no longer exists, with Resume from Transcript and Close Tab, never Reconnecting forever.",
      props: { ...base, session: "demo-lane", unavailable: { reason: "gone" } },
    },
    unreached: {
      note: "A sender chip's tab for a chat on a machine this Mac does not connect to: it says so, with no Reconnect that could never work.",
      props: { ...base, session: "demo-box/lane", unavailable: { reason: "unreached", machine: "demo-box" } },
    },
  },
});
