import { componentEntry } from "../../../gallery/format";
import { ShimmerText } from "./ShimmerText";
import { ShimmerCadenceContext } from "./shimmerEnabledContext";
import { DEFAULT_SHIMMER_CADENCE, type ShimmerCadence } from "./shimmerCadence";

type Pace = "current" | "word-band" | "mid-band" | "letter-band";
type Look = "eased" | "linear" | "strong" | "settle";

const CADENCES: Record<Pace, ShimmerCadence> = {
  current: DEFAULT_SHIMMER_CADENCE,
  "word-band": { firstMs: 600, sweepMs: 1400, everyMs: 5000 },
  "mid-band": { firstMs: 600, sweepMs: 1200, everyMs: 4500 },
  "letter-band": { firstMs: 600, sweepMs: 1600, everyMs: 5000 },
};

const LINES = ["Thinking", "Running agent 47s", "Considering the next step"];

function ShimmerPacing({ pace, look }: { pace: Pace; look: Look }) {
  return (
    <div className="acpmux-shell cv-shimmer-pacing" data-pace={pace} data-look={look}>
      <ShimmerCadenceContext value={CADENCES[pace]}>
        <div className="cv-shimmer-pacing__lines">
          {LINES.map((line) => (
            <span key={line} className="cv-shimmer__row">
              <span className="cv-thinking is-shimmer">
                <ShimmerText text={line} />
              </span>
            </span>
          ))}
        </div>
      </ShimmerCadenceContext>
    </div>
  );
}

export default componentEntry<{ pace: Pace; look: Look }>({
  id: "agent-pane.shimmer-pacing",
  title: "Thinking shimmer: pacing and easing",
  area: "Agent pane",
  pane: true,
  height: 180,
  widths: { narrow: 360, normal: 560 },
  covers: [
    "agent-session/acpmux/conversation/ShimmerText.tsx#ShimmerText",
    "agent-session/acpmux/conversation/ShimmerText.tsx#ShimmerCadenceContext",
  ],
  keywords: ["shimmer", "glimmer", "thinking", "pacing", "cadence", "band", "easing"],
  styles: () =>
    Promise.all([import("../styles.css"), import("./conversation.css"), import("./ShimmerPacing.gallery.css")]),
  load: async () => ShimmerPacing,
  variants: {
    current: { note: "Shipped cadence with the shared easing.", props: { pace: "current", look: "eased" } },
    "word-band": { note: "A slower sweep with a word-width stripe.", props: { pace: "word-band", look: "eased" } },
    "mid-band": { note: "A medium stripe and cadence.", props: { pace: "mid-band", look: "eased" } },
    "letter-band": { note: "A narrow stripe and slow cadence.", props: { pace: "letter-band", look: "eased" } },
    eased: { note: "The shared sweep curve.", props: { pace: "current", look: "eased" } },
    linear: { note: "A constant-speed sweep for comparison.", props: { pace: "current", look: "linear" } },
    strong: { note: "A stronger ease-in and ease-out curve.", props: { pace: "current", look: "strong" } },
    settle: { note: "A quick ease-out settle curve.", props: { pace: "current", look: "settle" } },
  },
});
