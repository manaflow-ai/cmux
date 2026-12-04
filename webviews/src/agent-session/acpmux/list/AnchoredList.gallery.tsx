// l10n-allow-file: synthetic transcript for the anchored list's gallery entry.
import { componentEntry } from "../../../gallery/format";
import { activity, assistant, tool, user } from "../../../gallery/fixtures/acpmux";
import { newReferenceScopeCache, referenceScopes } from "../conversation/bareReferences";
import { AnchoredList } from "./AnchoredList";

// Enough turns to scroll: the list opens at the latest row, and scrolling up mounts the rows above.
const rows = Array.from({ length: 12 }, (_, turn) => [
  user(`Turn ${turn + 1}: check the build and say what changed.`, turn * 4 + 1),
  activity(
    [
      tool(`Read build result ${turn + 1}`, "other", "completed", {
        output: `{"status":"passed","checks":${12 + turn},"warnings":0}`,
        startedAt: 1000,
        endedAt: 3300,
      }),
    ],
    turn * 4 + 2,
    { id: `list-tool-${turn}` },
  ),
  assistant(
    `The build passed with ${12 + turn} checks.\n\nNothing else changed in turn ${turn + 1}: the same files, the same warnings, and the result is the one above.`,
    turn * 4 + 3,
  ),
]).flat();
const cache = newReferenceScopeCache();
const references = { cache, scopeOf: referenceScopes(rows, cache) };
const noFolds = new Set<string>();

function AnchoredListAtEnd() {
  return (
    <div className="acpmux-shell">
      <AnchoredList
        rows={rows}
        sessionId="anchored-list"
        expanded={noFolds}
        onToggleActivity={() => {}}
        references={references}
        streams
        jumpButton
      />
    </div>
  );
}

export default componentEntry<Record<string, never>>({
  id: "agent-pane.anchored-list",
  title: "Transcript on the anchored list",
  area: "Agent pane",
  height: 520,
  pane: true,
  covers: ["agent-session/acpmux/list/AnchoredList.tsx#AnchoredList"],
  load: async () => AnchoredListAtEnd,
  styles: () => Promise.all([import("../styles.css"), import("../conversation/conversation.css")]),
  variants: {
    end: {
      props: {},
      note: "Opens at the latest row with the composer gap under it. Scroll up: rows above mount at their place and Jump to latest shows.",
    },
  },
});
