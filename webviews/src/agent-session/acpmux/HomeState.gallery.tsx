// l10n-allow-file: gallery fixture labels, not shipped UI.
//
// Leo's Home (2026-11-19, his NIGHTLY, dark): one Needs you card for a tab an agent marked and the
// composer's Projects and This Mac pickers, from the shared
// scene (gallery/fixtures/HomeStateScene.tsx), which the golden scene draws too.
import { componentEntry } from "../../gallery/format";
import { HomeStateScene } from "../../gallery/fixtures/HomeStateScene";

export default componentEntry<Record<string, never>>({
  id: "agent-pane.home-state",
  title: "Home: Leo's Needs you card and pickers",
  area: "Agent pane",
  pane: true,
  height: 640,
  widths: { narrow: 420, normal: 640, wide: 900 },
  anchors: [{ selector: ".home-state-scene" }],
  covers: ["agent-session/acpmux/HomeInbox.tsx#HomeInbox"],
  styles: () => import("./styles.css"),
  load: async () => HomeStateScene,
  variants: {
    leo: {
      note: "Leo's screenshot: one marked tab a day old, ~/Projects on This Mac.",
      props: {},
    },
  },
});
