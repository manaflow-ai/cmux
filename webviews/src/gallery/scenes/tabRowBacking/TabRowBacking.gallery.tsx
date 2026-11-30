// l10n-allow-file: gallery stress fixture for the native tab row, not shipped UI.
import { componentEntry } from "../../format";
import { TabRowBacking } from "./TabRowBacking";

export default componentEntry({
  id: "chrome.tab-row-backing",
  title: "Tab row backing in see-through windows",
  area: "Native",
  height: 480,
  widths: { normal: 900 },
  covers: ["gallery/scenes/tabRowBacking/TabRowBacking.tsx#TabRowBacking"],
  load: async () => TabRowBacking,
  variants: {
    busy: {
      props: { backdrop: "busy" },
      note: "Two-tone or gooey on, 30 % and 60 % window tint over black and white stripes. Numbers: unselected / selected label contrast, worst of a black and a white desktop; after aims at 3:1 and 4.5:1 and stops there.",
    },
    picture: {
      props: { backdrop: "picture" },
      note: "The same rows over a picture: the backing is the least that reads, so the picture still shows through the row.",
    },
  },
});
