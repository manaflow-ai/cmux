// l10n-allow-file: gallery captions and stand-in chip labels, not shipped copy.
//
// A started chat's composer with its place control (Local, Auto) beside the model and mode chips.
// Before cmux#71354 the control reached only the location strip, which shows before the first send,
// so a started chat had no way to turn AutoCloud on or off. Leo, 2026-11-27: "remember we need to be
// able to toggle a chat on and off of autocloud".
import { componentEntry } from "../../gallery/format";
import type { PlaceState } from "./place/placeModel";

type Props = { place: "twoLocal" | "twoAuto" | "twoAutoCloud" };

export default componentEntry<Props>({
  id: "agent-pane.started-chat-place",
  title: "Started chat: AutoCloud on or off beside model and mode",
  area: "Agent pane",
  pane: true,
  covers: ["agent-session/acpmux/Composer.tsx"],
  widths: { narrow: 400, normal: 760, wide: 1040 },
  height: 260,
  styles: async () => {
    await import("./styles.css");
    await import("./composerLook.css");
    await import("./composerLocation.css");
  },
  load: async () => {
    const { Composer } = await import("./Composer");
    const { PlaceControl } = await import("./place/PlaceControl");
    const { PLACES } = await import("./place/fixtures");
    const { assistant, chat, user } = await import("../../gallery/fixtures/acpmux");
    const snapshot = chat([
      user("Add retries to the upload client", 2),
      assistant("Done: three retries with backoff.", 1),
    ]);
    // Stand-ins for the model and mode chips; the place control is the shipped one.
    const Chips = () => (
      <>
        <button type="button" className="acpmux-chip">
          Opus
        </button>
        <button type="button" className="acpmux-chip">
          Default
        </button>
      </>
    );
    const onMode = () => undefined;
    return function StartedChatPlace({ place }: Props) {
      return (
        <Composer
          snapshot={snapshot}
          chips={Chips}
          placeControl={<PlaceControl place={PLACES[place] as PlaceState} look="menu" onMode={onMode} />}
          onSend={() => true}
          onStop={() => undefined}
        />
      );
    };
  },
  variants: {
    "autocloud-off": {
      note: "A started chat on this Mac with AutoCloud off: the chip reads Local, beside model and mode.",
      props: { place: "twoLocal" },
    },
    "autocloud-on": {
      note: "AutoCloud turned on for this chat mid-conversation, still on this Mac.",
      props: { place: "twoAuto" },
    },
    "autocloud-on-cloud": {
      note: "AutoCloud on and moved to its Cloud VM; picking Local in the chip brings it back.",
      props: { place: "twoAutoCloud" },
    },
  },
});
