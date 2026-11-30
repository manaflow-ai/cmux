import { queryTerms } from "../search";

export const escaped = (term: string) => term.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/** The query's terms that mark something in `texts` (Highlight's own match), as a query. Highlight
 * marks the same with it, and it stays equal while a keystroke changes only terms these texts do
 * not show (a row matched on its help or keywords), so the row's props stay equal. */
export function markingQuery(query: string, texts: readonly string[]): string {
  return queryTerms(query)
    .filter((term) => {
      const pattern = new RegExp(escaped(term), "i");
      return texts.some((one) => pattern.test(one));
    })
    .join(" ");
}
