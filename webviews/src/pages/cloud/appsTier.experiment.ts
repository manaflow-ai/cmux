// l10n-allow-file: gallery experiment metadata.
import { defineExperiment } from "../../experiments/experiment";

export const appsTier = defineExperiment({
  id: "apps-tier",
  title: "Publish Cloud previews as apps",
  description: "Compare the preview toolbar and sidebar with the Apps tier setting off and on.",
  arms: {
    off: { label: "Off", description: "Open the temporary preview." },
    on: { label: "On", description: "Publish a version from the preview and open kept apps from the sidebar." },
  },
  defaultArm: "off",
});
