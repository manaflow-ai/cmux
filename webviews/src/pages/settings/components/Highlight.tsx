import { useContext } from "react";
import { queryTerms } from "../search";
import { SearchMarks } from "./searchMarks";

const escaped = (term: string) => term.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
let cachedQuery: string | undefined;
let cachedPattern: RegExp | null = null;

function patternForQuery(query: string): RegExp | null {
  if (cachedQuery === query) return cachedPattern;
  const terms = queryTerms(query);
  cachedQuery = query;
  if (terms.length === 0) {
    cachedPattern = null;
  } else {
    let parts = escaped(terms[0]!);
    for (let i = 1; i < terms.length; i += 1) parts += `|${escaped(terms[i]!)}`;
    cachedPattern = new RegExp(`(${parts})`, "gi");
  }
  return cachedPattern;
}

/** `text` with every occurrence of the search's terms (SearchMarks) wrapped in <mark>. */
export function Highlight({ text }: { text: string }) {
  const pattern = patternForQuery(useContext(SearchMarks));
  if (!pattern) return text;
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
