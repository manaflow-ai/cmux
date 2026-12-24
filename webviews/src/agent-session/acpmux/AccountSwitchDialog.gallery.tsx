// l10n-allow-file: gallery fixtures, not shipped UI.
import { componentEntry } from "../../gallery/format";
import type { AccountSwitchDialog } from "./AccountSwitchDialog";

type Props = Parameters<typeof AccountSwitchDialog>[0];

const base: Props = {
  ask: { sessionId: "gallery-chat", from: "me@example.com", to: "work@example.com", answer: () => undefined },
  turn: false,
  tasks: 0,
};

export default componentEntry<Props>({
  id: "agent-pane.account-switch",
  title: "Switch account alert",
  area: "Agent pane",
  covers: ["agent-session/acpmux/AccountSwitchDialog.tsx#AccountSwitchDialog"],
  pane: true,
  load: () => import("./AccountSwitchDialog").then((module) => module.AccountSwitchDialog),
  widths: { narrow: 320, normal: 640, wide: 900 },
  height: 420,
  variants: {
    idle: {
      note: "A started chat with no turn running: what the chat keeps, then what a switch costs.",
      props: base,
    },
    running: {
      note: "A turn runs: the first line says the switch stops it.",
      props: { ...base, turn: true },
    },
    "subagents-running": {
      note: "A turn, subagents and background commands run: the line counts what is running now.",
      props: { ...base, turn: true, tasks: 3 },
    },
    "long-name": {
      note: "An account with a long address wraps in the title and never widens the alert.",
      props: {
        ...base,
        ask: { ...base.ask, to: "alexandria.montgomery-fitzgerald+engineering@subsidiary.example.com" },
      },
    },
  },
});
