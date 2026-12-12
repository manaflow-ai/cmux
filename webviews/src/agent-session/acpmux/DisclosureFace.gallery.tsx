// l10n-allow-file: gallery labels are fixture content, not shipped UI.
// The shared label + chevron face (DisclosureFace, ui/ghost.css `.ui-disclosure-face`): the two chips
// whose chevrons touched their last letter (Leo, 2026-11-27: "these chevrons are too close dont we
// have any guidelines for these yet?"), redrawn through the face, and one capped at 120 px so its
// words ellipsize before the chevron. test/disclosure-chevron-gap.test.ts measures this entry's
// `space-1` variant: each chevron's ink 3-8 px after its words, never cut.
import { componentEntry } from "../../gallery/format";
import { DisclosureFace } from "./DisclosureFace";

type Props = { capped?: boolean };

const CHIPS = ["Sonnet 5.5", "This Mac"];

function DisclosureFaceGallery({ capped = true }: Props) {
  return (
    <div style={{ display: "flex", flexWrap: "wrap", gap: 12, padding: 16, alignItems: "center" }}>
      {CHIPS.map((label) => (
        <button key={label} type="button" className="ui-button" aria-haspopup="menu">
          <DisclosureFace>{label}</DisclosureFace>
        </button>
      ))}
      <button type="button" className="ui-button" aria-haspopup="menu" style={capped ? { maxWidth: 120 } : undefined}>
        <DisclosureFace>manaflow-ai/cmux feat-cmux-next worktree</DisclosureFace>
      </button>
    </div>
  );
}

export default componentEntry<Props>({
  id: "ui.disclosure-face",
  title: "Disclosure face",
  area: "UI primitives",
  height: 120,
  widths: { narrow: 400, wide: 760 },
  covers: ["agent-session/acpmux/DisclosureFace.tsx#DisclosureFace"],
  load: async () => DisclosureFaceGallery,
  styles: () => Promise.all([import("../../ui/ui.css")]),
  variants: {
    "space-1": { props: { capped: true } },
  },
});
