// l10n-allow-file: experiment descriptions are gallery/debug text, never shown in the pane.
import { defineExperiment } from "../../../experiments/experiment";

/// The thread minimap's shape. `compact` (the default) is the wave: the Codex desktop rail from
/// #22228, one 10 px row per prompt centered on the transcript, the prompts on screen lit as a band
/// that follows the scroll, and the ticks under the pointer magnifying like the Dock. It is back as
/// the default because the full-height map that replaced it (#22784) was not what Leo asked for
/// (2026-10-22: "Why did you turn it into a whole mini map? ... I didn't want the mini map." and
/// "It's just the lines they dont animtate"). Its list never draws a scroller and sits
/// over the transcript (position sticky, no height), so it shifts no layout on a tab switch. The
/// full-height map (`full`, #22784) is removed (Leo, 2026-12-08: "the chat minimap option "full
/// map" is not good let's get rid of it for now as a setting"): a stored `full` is no arm, so it
/// reads as the default rail. `off` draws none (#23735); Previous and Next Turn and the
/// bookmarked-prompt steps still work. Dogfood switches from `cmux.experiments`:
/// {"thread-minimap-layout":"off"}.
export const threadMinimapLayout = defineExperiment({
  id: "thread-minimap-layout",
  title: "Thread minimap layout",
  description: "Whether the transcript draws the compact Codex rail or no minimap at all.",
  arms: {
    off: { label: "Off", description: "No minimap: nothing at the transcript's left edge, only the shared scroller." },
    compact: { label: "Compact", description: "The Codex rail: one 10 px row per prompt, centered on the transcript." },
  },
  defaultArm: "compact",
});
