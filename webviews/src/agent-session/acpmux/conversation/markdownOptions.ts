// What a reply's words are drawn with, put together once: for Markdown.tsx and for the rows the app's Metal
// transcript draws (metalRows/md/reply.ts).
import type { StartedMentions } from "../started/startedSessionCardModel";
import type { HelperLinkIndex } from "./helperLinks";
import type { InlineOptions } from "./inlineMarkdown";
import type { MdBlock } from "./markdownModel";

export type MarkdownOptions = Pick<
  InlineOptions,
  | "linkIcon"
  | "githubRepository"
  | "allowBareFallback"
  | "overBudget"
  | "commits"
  | "thumbnails"
  | "skills"
  | "tools"
  | "commonmark"
  | "claims"
> & {
  /** The reply's footnote ids in the order it refers to them, joined by spaces. */
  noteIds: string;
  /** What each note's element id starts with. */
  notePrefix: string;
  started?: StartedMentions;
  helpers?: HelperLinkIndex;
};

export function markdownOptions({
  linkIcon,
  githubRepository,
  allowBareFallback,
  overBudget,
  commits,
  thumbnails,
  skills,
  tools,
  commonmark,
  claims,
  noteIds,
  notePrefix,
  started,
  helpers,
}: MarkdownOptions): InlineOptions {
  const ids = noteIds ? noteIds.split(" ") : [];
  const numbers = new Map(ids.map((id, index) => [id, index + 1]));
  return {
    linkIcon,
    githubRepository,
    ...(allowBareFallback === false ? { allowBareFallback } : {}),
    notes: { numbers, anchor: (id) => `${notePrefix}fn-${id}` },
    overBudget,
    ...(started ? { started } : {}),
    ...(helpers ? { helpers } : {}),
    ...(commits ? { commits } : {}),
    ...(thumbnails === false ? { thumbnails } : {}),
    ...(skills?.size ? { skills } : {}),
    ...(tools ? { tools } : {}),
    ...(commonmark ? { commonmark } : {}),
    ...(claims?.length ? { claims } : {}),
  };
}

/// Notes stand in the order the reply refers to them, one it never refers to last.
export function noteRank(block: MdBlock, opts: InlineOptions): number {
  return block.type === "footnote" ? (opts.notes?.numbers.get(block.id) ?? Number.MAX_SAFE_INTEGER) : 0;
}
