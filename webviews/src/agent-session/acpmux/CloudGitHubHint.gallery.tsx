// l10n-allow-file: gallery fixtures, not shipped UI.
import { componentEntry } from "../../gallery/format";
import type { CloudGitHubHint } from "./CloudGitHubHint";

type Props = Parameters<typeof CloudGitHubHint>[0];

const base: Props = {
  onSetUp: () => undefined,
  onClose: () => undefined,
};

export default componentEntry<Props>({
  id: "agent-pane.cloud-github-hint",
  title: "Cloud GitHub setup strip",
  area: "Agent pane",
  covers: ["agent-session/acpmux/CloudGitHubHint.tsx#CloudGitHubHint"],
  pane: true,
  load: () => import("./CloudGitHubHint").then((module) => module.CloudGitHubHint),
  widths: { narrow: 360, normal: 640, wide: 900 },
  height: 120,
  variants: {
    default: {
      note: "One-time dismissible inline strip above the composer when Cloud is selected and GitHub is not set up, recommending the cmux GitHub App install.",
      props: base,
    },
  },
});
