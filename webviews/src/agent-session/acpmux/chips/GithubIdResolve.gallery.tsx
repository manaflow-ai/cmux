// l10n-allow-file: gallery fixtures (sample prose), not shipped UI.
// A bare Actions run or commit links where its words point at once, then moves in place to the
// repository the host finds it in (Leo 2026-12-05: "i feel like we're not heuristic-ing the github
// links and previews well enough sometimes?"). Every look renders the real reply renderer.
import { componentEntry } from "../../../gallery/format";
import type { Play } from "../../../gallery/play";
import type { GithubIdResolveLook } from "../../../gallery/fixtures/GithubIdResolvePreview";

const openCard: Play = async (ctx) => {
  await ctx.hover({ selector: "a.cv-chip.is-ref" });
  await ctx.waitFor(() => ctx.document.querySelector(".cv-link-preview"));
};

export default componentEntry<{ look: GithubIdResolveLook }>({
  id: "agent-pane.github-id-resolve",
  title: "A bare run or commit moved to the repository that has it",
  area: "Agent pane",
  height: 300,
  widths: { narrow: 360, normal: 640, wide: 860 },
  covers: [
    "agent-session/acpmux/chips/ResolvedIdChip.tsx#ResolvedIdChip",
    "agent-session/acpmux/chips/githubIdStore.ts#useIdResolution",
  ],
  load: () =>
    import("../../../gallery/fixtures/GithubIdResolvePreview").then((module) => module.GithubIdResolvePreview),
  styles: () =>
    Promise.all([
      import("../../shared/styles.css"),
      import("../styles.css"),
      import("../conversation/conversation.css"),
      import("./chips.css"),
    ]),
  variants: {
    before: {
      props: { look: "before" },
      play: openCard,
      note: "Before: in a chat whose folder is acme/workspace, run 47442234064 links to acme/workspace, where it does not exist.",
    },
    after: {
      props: { look: "after" },
      play: openCard,
      note: "After: the host finds it in manaflow-ai/cmux only; the chip's link moves there in place.",
    },
    both: {
      props: { look: "both" },
      play: openCard,
      note: "Found in both: the link stays where its words point, and the card lists each repository that has it.",
    },
  },
});
