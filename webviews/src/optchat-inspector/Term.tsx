import { useId, type ReactNode } from "react";
import type { Term as TermId } from "./glossary";
import { useStrings } from "./strings";

/** A word with a dotted underline that explains itself on hover or keyboard focus. */
export function Term({ id, children }: { id: TermId; children?: ReactNode }) {
  const tip = useId();
  const s = useStrings();
  return (
    <button type="button" className="term" aria-describedby={tip}>
      {children ?? id}
      <span role="tooltip" id={tip} className="tip">
        {s.t(`glossary.${id}`)}
      </span>
    </button>
  );
}
