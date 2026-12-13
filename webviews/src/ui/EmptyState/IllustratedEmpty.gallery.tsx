// l10n-allow-file: gallery fixtures, not shipped UI.
// The empty states (Leo, 2026-10-26: "they're just gray and very sad... it's not cute. It's not
// happy."): one plain line and one useful button, for the three empty cases of the NEXT web UI.
// Light and dark come from the stage. No shipped surface passes `art`; IllustratedEmpty.test.tsx
// covers the art box.
//   no-chats (Chief Dock): the compact `beside` row; the folded deck is 68 px tall.
//   no-prs (GitHub page): `above`, centered on the page.
//   no-results (Messages list): `above`; the list column centers its empty slot already.
import { componentEntry } from "../../gallery/format";
import type { IllustratedEmptyProps } from "./IllustratedEmpty";

const noop = () => undefined;

type Case = { line: string; label: string; layout: IllustratedEmptyProps["layout"] };

const CASES: Record<"no-chats" | "no-prs" | "no-results", Case> = {
  "no-chats": { line: "No chats yet", label: "New chat", layout: "beside" },
  "no-prs": {
    line: "This page shows a GitHub pull request. Open one from a chat.",
    label: "Your pull requests on GitHub",
    layout: "above",
  },
  "no-results": { line: "No Results", label: "Clear Search", layout: "above" },
};

const variants: Record<string, { note: string; props: IllustratedEmptyProps }> = {};
for (const [name, { line, label, layout }] of Object.entries(CASES) as [keyof typeof CASES, Case][])
  variants[name] = { note: `${name}: ${layout} (shipped)`, props: { line, action: { label, onClick: noop }, layout } };

export default componentEntry<IllustratedEmptyProps>({
  id: "ui.illustrated-empty",
  title: "Illustrated empty state",
  area: "Pages",
  covers: ["ui/EmptyState/IllustratedEmpty.tsx#IllustratedEmpty"],
  keywords: ["empty", "no results", "no chats", "illustration"],
  height: 240,
  load: () => import("./IllustratedEmpty").then((module) => module.IllustratedEmpty),
  variants,
});
