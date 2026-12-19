// l10n-allow-file: gallery replay entry metadata for queued UserBubbles, annotations, and Stop & send.
// gallery-card-omit: katex, shiki, chat-fonts, emoji, model-catalog, github-refs, tool-tiles, agent-brands, diagrams
import { componentEntry } from "../../../gallery/format";
import type { QueuedBubblesReplayProps } from "../../../gallery/fixtures/QueuedBubblesReplayFixture";

export default componentEntry<QueuedBubblesReplayProps>({
  id: "agent-pane.queued-bubbles-replay",
  title: "Queued UserBubbles, Annotations & Stop & Send Replay",
  area: "Agent pane",
  height: 520,
  covers: [
    "agent-session/acpmux/conversation/UserBubble.tsx#UserBubble",
    "agent-session/acpmux/conversation/PendingSteer.tsx#PendingActionsRow",
    "agent-session/acpmux/annotations/AnnotationChip.tsx#AnnotationChip",
  ],
  styles: async () => {
    await import("../styles.css");
    await import("./conversation.css");
    await import("../composerStates.css");
    await import("../annotations/annotations.css");
    await import("../../../gallery/fixtures/QueuedBubblesReplayFixture.css");
  },
  load: async () => (await import("../../../gallery/fixtures/QueuedBubblesReplayFixture")).QueuedBubblesReplay,
  variants: {
    "pr-82619": {
      note: "PR #82619: normal right-aligned UserBubbles with real inline screenshot, expandable AnnotationChip, and single Stop & send control.",
      props: { initialMode: "pr-82619" },
    },
    "pr-82709": {
      note: "PR #82709: Antigravity mid-turn native steering replay without cancelling the running command.",
      props: { initialMode: "pr-82709" },
    },
    "before-82219": {
      note: "Before (#82219): legacy left-aligned Queued strip with detached thumbnail and blank annotation-only row.",
      props: { initialMode: "before-82219" },
    },
  },
});
