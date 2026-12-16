// l10n-allow-file: experiment descriptions are gallery (developer tool) text, never shown in the pane.
import { defineExperiment } from "../../../experiments/experiment";

/// How a pull request or issue reference in chat looks. Leo, 2026-12-16, comparing with another
/// agent app: "underlines on ours", "as well as the icon itself reflecting the mergedness/
/// openness/closedness of stuf...", "i feel like we should be like antigravity here". The chip has
/// a soft filled background, no underline, a hover state, and a leading mark that follows the
/// item's state (open green, draft grey, merged purple, closed red; neutral until known). The state
/// comes from the host's cache of GitHub reads (pullRequestStore.ts), registered in one batch.
export const refChipLook = defineExperiment({
  id: "ref-chip-look",
  title: "PR and issue reference chips",
  description: "Whether a GitHub reference is a filled chip whose icon shows the item's live state, and how loudly.",
  arms: {
    icon: { label: "Icon", description: "Soft chip, no underline, a state icon." },
    border: { label: "Icon and border", description: "As Icon, with a hairline border tinted by the state." },
    title: { label: "Icon and title", description: "As Icon, with the item's title and state in a tooltip." },
    link: { label: "Link (before)", description: "The GitHub mark in link colour, dotted underline." },
  },
  defaultArm: "icon",
});
