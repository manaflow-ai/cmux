// What the card of a read or a file search says around what it found (FileResultCard.tsx), for the card and for the rows
// the app's Metal transcript draws (metalRows/md/found.ts).
import type { Translate } from "../i18n";
import type { ReadPeek, SearchResult } from "./fileResults";

/// Rows a search card shows (a file's line and each of its matches) before "Show all N files".
export const SEARCH_PREVIEW_ROWS = 16;

export const searchRows = ({ files }: SearchResult): number =>
  files.reduce((sum, file) => sum + 1 + file.matches.length, 0);

/// "12 matches · 4 files". `lines`: a text search, whose numbered matches are counted; one for files alone counts files.
export const searchSummary = (t: Translate, { files, matches, truncated }: SearchResult, lines: boolean): string =>
  [
    lines && matches > 0 ? t("fileCards.matches", { n: matches }) : undefined,
    t("fileCards.files", { n: files.length }),
    // The harness cut its own list short: the card says so rather than look complete.
    truncated ? t("fileCards.truncated") : undefined,
  ]
    .filter(Boolean)
    .join(" · ");

/// The words that open and fold a search with more rows than its card shows.
export const searchFold = (t: Translate, { files }: SearchResult): { more: string; less: string } => ({
  more: t("fileCards.showAllFiles", { n: files.length }),
  less: t("shell.showLess"),
});

/// "Lines 12–40".
export const readRange = (t: Translate, { start, end }: ReadPeek): string =>
  start === end ? t("fileCards.oneLine", { n: start }) : t("fileCards.lineRange", { start, end });
