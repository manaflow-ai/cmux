// l10n-allow-file: gallery fixture data, not shipped UI.
import { componentEntry } from "../../../gallery/format";
import { PullRequestMerge, type Merging } from "./PullRequestMerge";
import type { PullRequestOps } from "./pullRequestOps";
import "./header.css";

function HeaderActionStability({ busy = false }: { busy?: boolean }) {
  const merging: Merging = { step: busy ? "merging" : "confirm" };
  const prOps: PullRequestOps = {
    identity: "gallery-pr",
    merging,
    confirm: { label: busy ? "Merging" : "Confirm merge", enabled: !busy, run: () => undefined },
    cancel: { label: "Cancel", enabled: !busy, run: () => undefined },
    messages: [],
    question: "Merge this pull request?",
  };
  return (
    <div style={{ width: 280, padding: 8 }}>
      <PullRequestMerge ops={prOps} />
    </div>
  );
}

export default componentEntry({
  id: "agent-pane.header-action-stability",
  title: "PR stable actions",
  area: "Agent pane",
  pane: true,
  height: 240,
  widths: { narrow: 320, normal: 420 },
  covers: ["ui/StableLabel.tsx", "agent-session/acpmux/header/PullRequestMerge.tsx"],
  load: async () => HeaderActionStability,
  variants: {
    idle: {
      note: "Confirm merge reserves its busy-state label width.",
      props: {},
    },
    busy: {
      note: "Merging keeps the same width as its idle control.",
      props: { busy: true },
    },
  },
});
