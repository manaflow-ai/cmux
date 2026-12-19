// l10n-allow-file: experiment descriptions are gallery (developer tool) text, never shown in the pane.
import { defineExperiment } from "../../../experiments/experiment";

/// How a finished turn the person steered mid-turn folds. A steer keeps the reply before it in sight
/// (cmux#37245), which used to draw the work around it as run lines beside the closed "Worked for": two
/// folds for one turn (Leo, 2026-11-07: "there's two competing sort of folds in here", "this could have
/// been, like, tucked inside the worked for", "when you open the worked for, that, like, finished two,
/// whatever, that's already automatically expanded"). Compare in `agent-pane.one-fold-per-turn`.
/// The shipped default, `in-order`, folds each stretch where it ran: the turn's Worked for ends at a message
/// that came in mid-turn (the person's steer, another agent's message) and the work after it folds
/// under its own line below it. The other arms drew one Worked for at the turn's top, which pulled the
/// work after the message up above it (Leo, 2026-11-11: "it sort of, like, steals commands that came
/// in, perhaps, like, in between something, and it just shunts them to the top, like it rewrites the
/// transcript in a way").
/// `nested-open` remains an opt-in comparison arm for the earlier one-fold layout. It keeps every run
/// line under one Worked for and opens those nested lines with it.
/// Two more arms for Leo's steered-turn pick (hq#18554 section 4, 2026-11-22: "these cases are maybe
/// taste calls, but potentially we can just stick the steered together. not sure tho."), compared in
/// `agent-pane.steered-turn-layouts`: `stacked` draws the person's steers right under the prompt, then
/// one Worked for over the whole turn; `inline` folds the whole turn, each steer inside it where it
/// arrived.
/// `umbrella` (Leo, 2026-11-29, on one turn drawn as "Worked for 48s", "Worked for 33s", "Working for
/// 18s" split by his steers: "these should be under one umbrella working for i feel like potentially
/// since you didnt say anthing and it's a part of the same situation it's just that i steered you with
/// messages"): `in-order`, except a steer the agent said nothing before splits nothing. One "Working
/// for" stands over the whole stretch, live and ended, timed from the turn's start; the steer draws in
/// it where it arrived, and beside the closed "Worked for" so the person's own words never fold. A
/// steer after a reply still splits as `in-order` does, so that reply stays in sight above it.
export const turnFoldSteered = defineExperiment({
  id: "turn-fold-steered",
  title: "One fold for a steered turn",
  description:
    "Where a steered turn's work folds: in order around the steer, inside one Worked for, or beside it.",
  arms: {
    "in-order": {
      label: "In order",
      description:
        "A message that came in mid-turn ends the Worked for above it; the work after it folds below it.",
    },
    umbrella: {
      label: "One umbrella",
      description:
        "A steer the agent said nothing before stays under the turn's one Working for; after a reply it splits.",
    },
    "nested-open": {
      label: "Nested, open",
      description:
        "Opt-in comparison: every run line sits inside Worked for and is already open when it opens.",
    },
    nested: {
      label: "Nested, closed",
      description: "Every run line sits inside Worked for and opens on its own click.",
    },
    header: {
      label: "On the header",
      description: "Worked for's line names the work it holds; its run lines open with it.",
    },
    stacked: {
      label: "Steers stacked",
      description:
        "The person's steers stack under the prompt, live and finished; one Worked for holds the rest.",
    },
    inline: {
      label: "Steer inside the fold",
      description:
        "One Worked for holds the whole turn; each steer sits inside it where it arrived.",
    },
    split: {
      label: "Beside the fold",
      description:
        "Before: the run lines around the steer's reply draw beside the closed Worked for.",
    },
  },
  defaultArm: "in-order",
});
