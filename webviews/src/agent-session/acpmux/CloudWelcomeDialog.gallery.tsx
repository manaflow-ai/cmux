// l10n-allow-file: gallery fixtures, not shipped UI.
import { componentEntry } from "../../gallery/format";
import type { CloudWelcomeDialog } from "./CloudWelcomeDialog";

type Props = Parameters<typeof CloudWelcomeDialog>[0];

const base: Props = {
  open: true,
  onDismiss: () => undefined,
  onOpenSettings: () => undefined,
};

export default componentEntry<Props>({
  id: "agent-pane.cloud-welcome",
  title: "Welcome to cmux NEXT Cloud",
  area: "Agent pane",
  covers: ["agent-session/acpmux/CloudWelcomeDialog.tsx#CloudWelcomeDialog"],
  pane: true,
  load: () => import("./CloudWelcomeDialog").then((module) => module.CloudWelcomeDialog),
  widths: { narrow: 360, normal: 640, wide: 900 },
  height: 460,
  variants: {
    welcome: {
      note: "First-time Welcome to cmux NEXT Cloud glass dialog shown when the user picks Cloud and GitHub is not yet set up. Offers direct GitHub (Settings -> Cloud) and Environments (Settings -> Projects & Setup) setup rows plus Not now (Escape) and Open Cloud Settings (Return).",
      props: base,
    },
  },
});
