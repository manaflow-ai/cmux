// l10n-allow-file: gallery fixtures, not shipped UI.
// A started chat's AutoCloud on/off control in the composer's foot row (Composer.tsx, `chips`): the
// location strip that drew it before goes at the first send (locationRow.ts). Leo, 2026-11-30:
// "remember we need to be able to toggle a chat on and off of autocloud".
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import { ComposerFoot } from "../ComposerFoot";
import { PlaceControl } from "./PlaceControl";
import { PLACES } from "./fixtures";
import type { PlaceState } from "./placeModel";

type Props = { place: PlaceState };

const onMode = () => undefined;

function Stage({ place }: Props) {
  return (
    <div
      style={{
        display: "flex",
        flexDirection: "column",
        justifyContent: "flex-end",
        height: "100%",
        padding: "0 12px 12px",
        boxSizing: "border-box",
      }}
    >
      <form
        className="acpmux-composer"
        onSubmit={(event) => event.preventDefault()}
      >
        <div className="acpmux-composer-box" data-gallery-box="">
          <textarea aria-label="Prompt" placeholder="Ask anything" rows={2} />
        </div>
        <ComposerFoot>
          <span className="acpmux-location-readonly">Ask before edits</span>
          <PlaceControl look="menu" place={place} onMode={onMode} />
          <span style={{ flex: "1 1 auto" }} />
          <span className="acpmux-location-readonly">Opus 5.5 Medium</span>
        </ComposerFoot>
      </form>
    </div>
  );
}

const open: Play = async (ctx) => {
  await ctx.click({ selector: 'button[data-menu="Place"]' });
};

export default componentEntry<Props>({
  id: "agent-pane.place-foot",
  title: "Place control in a started chat's foot row",
  area: "Agent pane",
  covers: ["agent-session/acpmux/Composer.tsx#placeControl"],
  pane: true,
  load: async () => Stage,
  widths: { narrow: 360, normal: 720 },
  height: 220,
  variants: {
    "autocloud-off": {
      note: "Shipped: Settings > Machines' AutoCloud on, this started chat with AutoCloud off. The chip sits beside the permission mode in the row that stays after the first send.",
      props: { place: PLACES.twoLocal },
    },
    "autocloud-open": {
      note: "Its menu: Local (AutoCloud off) and Auto (AutoCloud on).",
      props: { place: PLACES.twoLocal },
      play: open,
    },
    "autocloud-on": {
      note: "AutoCloud on for this chat, still on this Mac.",
      props: { place: PLACES.twoAuto },
    },
    "autocloud-on-cloud": {
      note: "AutoCloud on and moved to its Cloud VM; Local brings it back.",
      props: { place: PLACES.twoAutoCloud },
    },
    "cloud-toggle-three": {
      note: "Cloud Toggle experiment on: Local, Cloud and Auto.",
      props: { place: PLACES.local },
    },
  },
});
