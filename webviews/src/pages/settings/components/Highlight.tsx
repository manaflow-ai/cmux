import { useContext } from "react";
import { queryTerms } from "../search";
import { SearchMarks } from "./searchMarks";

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
