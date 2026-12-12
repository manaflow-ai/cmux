// l10n-allow-file: gallery fixtures (sample pane names and labels), not shipped UI.
// The send dock of the markdown, diff and browser viewers: the count, Send with ⌘↩, and the caret's
// menu of the window's chats, terminals and Chief.
import { componentEntry } from "../gallery/format";
import { ViewerSendDock, type ViewerSendDockLabels } from "./ViewerSendDock";
import type { SendTargets } from "./sendTargets";

type Props = { count: number };

const LABELS: ViewerSendDockLabels = {
  send: "Send",
  sendTo: "Send to",
  count: (count) => (count === 1 ? "1 annotation" : `${count} annotations`),
  move: "Move",
  failed: "That pane did not take the annotations",
};

const TARGETS: SendTargets = {
  targets: [
    { id: "chat-1", kind: "chat", name: "Retry uploads" },
    { id: "term-1", kind: "terminal", name: "zsh" },
    { id: "chief", kind: "chief", name: "Chief" },
  ],
  default: "chat-1",
};

function DockStage({ count }: Props) {
  return (
    <div style={{ boxSizing: "border-box", height: "100%" }}>
      <ViewerSendDock
        count={count}
        labels={LABELS}
        loadTargets={() => Promise.resolve(TARGETS)}
        send={() => Promise.resolve(true)}
      />
    </div>
  );
}

export default componentEntry<Props>({
  id: "annotations.send-dock",
  title: "Annotations: the viewers' send dock",
  area: "Agent chat",
  height: 160,
  widths: { normal: 640 },
  covers: ["annotations/ViewerSendDock.tsx", "annotations/viewerSendDock.css"],
  load: async () => DockStage,
  variants: {
    idle: {
      props: { count: 3 },
      note: "Three annotations on a file: the count, Send (⌘↩) to the last chat, and the caret's Send to menu.",
    },
    single: {
      props: { count: 1 },
      note: "One annotation: the count in the singular.",
    },
  },
});
