// l10n-allow-file: gallery fixtures, not shipped UI.
import { componentEntry } from "../../gallery/format";
import type { IncludedZdrHint } from "./IncludedZdrHint";

type Props = Parameters<typeof IncludedZdrHint>[0];

const onSeeHow = () => undefined;
const onClose = () => undefined;

export default componentEntry<Props>({
  id: "agent-pane.included-zdr-hint",
  title: "Zero data retention hint over a Cloud chat's composer",
  area: "Agent pane",
  covers: ["agent-session/acpmux/IncludedZdrHint.tsx#IncludedZdrHint"],
  pane: true,
  load: () => import("./IncludedZdrHint").then((module) => module.IncludedZdrHint),
  widths: { narrow: 360, normal: 640, wide: 900 },
  height: 120,
  variants: {
    line: {
      note: "One quiet row in the Cloud hint's look, for a person on the plan's included model in zero data retention: it says the mode is on and how much more included usage turning it off gives (the backend's multiplier), See how opens the consent sheet, and the X closes it for the install.",
      props: { times: 3, onSeeHow, onClose },
    },
    "other-multiplier": {
      note: "The number is whatever the backend says; the page writes none.",
      props: { times: 2, onSeeHow, onClose },
    },
  },
});
