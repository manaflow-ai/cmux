import type { ReactNode } from "react";
import { openNeedsYou } from "./links";
import { NeedsYouMark } from "./NeedsYouMark";

/// A reply's link to an open ask (`cmux://needs-you/<permissionId>`): opens the header's list on it.
export function NeedsYouLink({ ask, children }: { ask: string; children: ReactNode }) {
  return (
    <button type="button" className="cv-link is-needs-you" onClick={() => openNeedsYou(ask)}>
      <NeedsYouMark size={12} />
      {children}
    </button>
  );
}
