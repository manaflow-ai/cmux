import { createContext, useContext } from "react";
import { queryTerms } from "../search";

/**
 * The search query whose terms Highlight marks: the search results provide it, every other place
 * reads "" and marks nothing. A context, not a prop: a keystroke draws again only the marked texts,
 * not the rows, slots and groups around them (searchRenders.test.tsx). As a prop it drew about 60
 * groups, 50 slots and 24 rows with their menus again on a first letter (WebKit profile, 2026-12-03).
 * A CSS highlight instead of <mark>s drew no text at all, but WebKit checks every range for every
 * text box it paints: a common first letter's 600 ranges took a key 200 to 300 ms in the app.
 */
export const SearchMarks = createContext("");

const escaped = (term: string) => term.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/** `text` with every occurrence of the search's terms (SearchMarks) wrapped in <mark>. */
export function Highlight({ text }: { text: string }) {
  const terms = queryTerms(useContext(SearchMarks));
  if (terms.length === 0) return text;
  const pattern = new RegExp(`(${terms.map(escaped).join("|")})`, "gi");
  const parts = text.split(pattern);
  return (
    <>
      {parts.map((part, index) =>
        index % 2 === 1 ? (
          // oxlint-disable-next-line react/no-array-index-key -- parts are positional and static
          <mark key={index}>{part}</mark>
        ) : (
          part
        ),
      )}
    </>
  );
}
