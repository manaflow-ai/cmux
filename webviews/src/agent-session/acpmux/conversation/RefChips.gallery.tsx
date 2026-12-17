// l10n-allow-file: gallery fixtures (sample pull requests), not shipped UI.
// GitHub references as chips whose icon follows the item's state (Leo 2026-12-16: "underlines on
// ours", "the icon itself reflecting the mergedness/openness/closedness", "i feel like we should
// be like antigravity here"). Each variant pins one arm of refChipLook.
import { componentEntry, type ChipHostFixture } from "../../../gallery/format";
import { GALLERY_NOW, minutesAgo } from "../../../gallery/clock";

function row(kind: "pull" | "issue", number: number, state: string, title: string) {
  const url = `https://github.com/acme/widgets/${kind === "pull" ? "pull" : "issues"}/${number}`;
  return [
    url,
    {
      pullRequest: {
        url,
        number,
        title,
        state,
        review: "",
        mergeable: "",
        author: "example-dev",
        updatedAt: new Date(minutesAgo(42)).toISOString(),
        baseRef: "main",
        headRef: "lane/sample",
        labels: [],
        additions: 10,
        deletions: 2,
        changedFiles: 1,
        files: [],
        ...(kind === "issue" ? { kind: "issue" as const } : {}),
      },
      fetchedAt: GALLERY_NOW / 1000 - 30,
    },
  ] as const;
}
const host: ChipHostFixture = {
  pullRequests: Object.fromEntries([
    row("pull", 101, "open", "Add retry to the sync worker"),
    row("pull", 102, "merged", "Cache the manifest"),
    row("pull", 103, "closed", "Rewrite the scheduler"),
    row("pull", 104, "draft", "Sketch the new settings page"),
    row("issue", 105, "open", "Sync stalls after sleep"),
    row("issue", 106, "closed", "Typo in the README"),
  ]),
};

export default componentEntry<Record<string, never>>({
  id: "agent-pane.ref-chips",
  title: "GitHub reference chips with state",
  area: "Agent pane",
  height: 300,
  widths: { narrow: 360, normal: 640 },
  covers: [
    "agent-session/acpmux/chips/LinkChips.tsx#UrlChip",
    "agent-session/acpmux/chips/refChipState.ts#useRefChipState",
  ],
  load: () => import("../../../gallery/fixtures/RefChipsPreview").then((module) => module.RefChipsPreview),
  styles: () =>
    Promise.all([
      import("../../shared/styles.css"),
      import("../styles.css"),
      import("./conversation.css"),
      import("../chips/chips.css"),
      import("../chips/linkCard.css"),
    ]),
  variants: {
    link: {
      chipHost: host,
      props: {},
      experiments: { "ref-chip-look": "link" },
      note: "Before: GitHub mark, dotted underline, no state.",
    },
    icon: {
      chipHost: host,
      props: {},
      experiments: { "ref-chip-look": "icon" },
      note: "(a) Soft chip, state icon. Recommended.",
    },
    border: {
      chipHost: host,
      props: {},
      experiments: { "ref-chip-look": "border" },
      note: "(b) As (a) with a state-tinted hairline border.",
    },
    title: {
      chipHost: host,
      props: {},
      experiments: { "ref-chip-look": "title" },
      note: "(c) As (a) with the title and state in a tooltip.",
    },
  },
});
