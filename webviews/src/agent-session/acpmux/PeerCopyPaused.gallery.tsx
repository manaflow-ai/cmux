// l10n-allow-file: gallery fixtures (machine names), not shipped UI.
// A chat on a paused Cloud machine (cmuxterm-hq#4755: "a paused machine's chat reads 'offline'.
// There is no Resume in the pane"). Before, the banner said the machine was offline; now it says a
// paused machine is paused with Resume, and spins while it starts. Compare arms shows the three
// places of Resume in the `paused-machine-resume` experiment; the actions row ships.
import { componentEntry } from "../../gallery/format";
import { GALLERY_NOW } from "../../gallery/clock";
import type { PeerCopyBanner } from "./PeerCopyBanner";
import { pausedMachineResume } from "../../chat/transcript/pausedMachine.experiment";

type Props = Parameters<typeof PeerCopyBanner>[0];

const copy = { peer: "dev-vm-2", capturedAt: GALLERY_NOW - 39 * 60_000, offline: true };
const onResume = () => undefined;
const refusedReconnect = () => Promise.reject(new Error("peer_unreachable: refused by doctor"));

export default componentEntry<Props>({
  id: "agent-pane.peer-copy-paused",
  title: "Peer chat while its Cloud machine is paused",
  area: "Agent pane",
  height: 140,
  covers: ["agent-session/acpmux/PeerCopyBanner.tsx#PeerCopyBanner"],
  pane: true,
  load: () => import("./PeerCopyBanner").then((module) => module.PeerCopyBanner),
  variants: {
    before: {
      note: "Before: a paused Cloud machine's chat says the machine is offline, with nothing to do about it.",
      props: { noteDelayMs: 0, copy, now: GALLERY_NOW },
    },
    paused: {
      note: "After: the machine is paused, and Resume starts it (the actions row, as the watch banner's choices).",
      props: { noteDelayMs: 0, copy, now: GALLERY_NOW, machine: "paused", onResume },
    },
    starting: {
      note: "After Resume, or while the machine boots: a spinner and Starting, no second Resume.",
      props: { noteDelayMs: 0, copy, now: GALLERY_NOW, machine: "starting", onResume },
    },
    offline: {
      note: "An offline machine's chat keeps its copy while the pane asks acpmux to redial it on its own: no Reconnect, and no \"Couldn't reconnect. Try again.\" when a redial is refused (Leo, 2026-11-22).",
      props: { noteDelayMs: 0, copy, now: GALLERY_NOW, onReconnect: refusedReconnect },
    },
    "paused-no-time": {
      note: "A copy that names no time.",
      props: { noteDelayMs: 0, copy: { peer: "dev-vm-2", offline: true }, machine: "paused", onResume },
    },
  },
  experiment: {
    definition: pausedMachineResume,
    script: [
      {
        name: "hover Resume",
        run: async (ctx) => {
          await ctx.hover({ deep: ".acpmux-peer-copy button" });
        },
      },
    ],
  },
});
