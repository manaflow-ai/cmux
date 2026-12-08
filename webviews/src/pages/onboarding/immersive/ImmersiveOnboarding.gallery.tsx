// l10n-allow-file: gallery fixtures, not shipped UI.
import { componentEntry } from "../../../gallery/format";
import type { ImmersiveGalleryProps } from "./galleryFixture";

export default componentEntry<ImmersiveGalleryProps>({
  id: "pages.onboarding-immersive",
  title: "Onboarding (immersive walk)",
  area: "Home and Chief",
  height: 720,
  widths: { narrow: 900, normal: 1100, wide: 1280 },
  covers: [
    "pages/onboarding/immersive/ImmersiveOnboarding.tsx",
    "pages/onboarding/immersive/immersive.css",
    "pages/onboarding/immersive/galleryFixture.tsx",
  ],
  load: async () => (await import("./galleryFixture")).ImmersiveGallery,
  styles: async () => {
    await import("../../../ui/ui.css");
    await import("../../shared/pageBase.css");
    await import("../styles.css");
    await import("./immersive.css");
  },
  variants: {
    "agents-none": {
      note: "No agent CLI found and Cloud off: the line offers installs only, no Cloud.",
      props: { stageIndex: 2, agents: "none", cloud: false },
    },
    "agents-rows": {
      note: "Agents found: each Install and Sign In names its agent; Launch at Login is a labelled switch; Continue.",
      props: { stageIndex: 2, agents: "rows" },
    },
    permissions: {
      note: "Computer Use: each Allow names its row; the dots reach only the stages already seen.",
      props: { stageIndex: 3 },
    },
    iphone: { note: "cmux on iPhone: one way on, Continue.", props: { stageIndex: 7 } },
    plans: { props: { stageIndex: 8 } },
    cloud: { props: { stageIndex: 9 } },
    finale: {
      note: "The last card: Welcome to cmux and its Continue; it waits for the click.",
      props: { stageIndex: 6 },
    },
    "tour-top": {
      note: "Tour beat 4's heading, no helper line.",
      props: { stageIndex: 1, surface: "tourTop", beat: 4 },
    },
    "tour-bottom": {
      note: "Tour beat 4's controls: Continue.",
      props: { stageIndex: 1, surface: "tourBottom", beat: 4 },
    },
  },
});
