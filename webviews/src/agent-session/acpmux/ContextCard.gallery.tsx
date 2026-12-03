// Gallery entry for the context card body. The composer ring entry also exercises its anchored
// hover shell, while this entry keeps the body directly inspectable in the component gallery.
import { componentEntry } from "../../gallery/format";
import { ContextCardBody } from "./ContextCard";
import looks from "virtual:cmux-gallery/looks";

const materialLook = looks.looks.find((look) => look.id === "material-addon");

function GalleryContextCard({ breakdown = true }: { breakdown?: boolean }) {
  return (
    <div className="ui-card ui-glass acpmux-context-card">
      <ContextCardBody
        used={131_400}
        size={1_000_000}
        onOpenDetails={() => undefined}
        breakdown={
          breakdown
            ? {
                maxTokens: 1_000_000,
                categories: [
                  { name: "Messages", kind: "used", tokens: 92_000 },
                  { name: "MCP tools", kind: "used", tokens: 21_400 },
                  { name: "System tools", kind: "used", tokens: 8_000 },
                  { name: "System prompt", kind: "used", tokens: 10_000 },
                  { name: "Free space", kind: "free", tokens: 868_600 },
                ],
              }
            : undefined
        }
      />
    </div>
  );
}

export default componentEntry<{ breakdown?: boolean }>({
  id: "agent-pane.context-card",
  title: "Context card",
  area: "Agent pane",
  pane: true,
  height: 260,
  widths: { narrow: 360, normal: 520, wide: 720 },
  covers: ["agent-session/acpmux/ContextCard.tsx#ContextCardBody"],
  styles: () => Promise.all([import("./styles.css"), import("./composerControls.css"), import("./contextCard.css")]),
  load: async () => GalleryContextCard,
  variants: {
    breakdown: { note: "The context card with category rows and its Details action.", props: { breakdown: true } },
    "breakdown-material": {
      note: "The same context card over the Material example look.",
      props: { breakdown: true },
      look: materialLook,
    },
  },
});
