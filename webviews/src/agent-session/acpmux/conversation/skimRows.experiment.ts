// l10n-allow-file: experiment descriptions are gallery (developer tool) text, never shown in the pane.
import { defineExperiment } from "../../../experiments/experiment";

/// Skim rows (VirtualTranscript `skimming`): a scroll frame that moves more than a viewport (a
/// scrollbar drag or a fast fling through a long chat's older history) mounts only the rows on screen in
/// full; its lead, trail and warm rows are stand-ins (conversation/standIns.ts) until a frame moves a
/// viewport or less. At drag speed nearly every row is new each frame (17 of 18 in a 20,000-row chat), and
/// building and laying out those rows was most of a 33 ms frame (bench/transcript-scroll-up.bench.ts
/// MODE=drag). The default is `off`: every frame mounts its full rows, as before.
export const skimRows = defineExperiment({
  id: "skim-rows",
  title: "Skim rows on a fast drag",
  description:
    "Drag a long chat's scrollbar fast: compare full lead and warm rows every frame with only the on-screen rows while a frame moves more than a viewport.",
  arms: {
    off: {
      label: "Full rows",
      description: "Every scroll frame mounts its view in full rows, however fast it moves.",
    },
    on: {
      label: "Stand-ins while skimming",
      description:
        "A frame that moves more than a viewport mounts only its on-screen rows; the rest return once it slows.",
    },
  },
  defaultArm: "off",
});
