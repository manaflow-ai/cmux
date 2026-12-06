// Older-history spinner mounted strictly when scrolled near the top of loaded history.
// Never mounts while following at the bottom (zero idle wakeups, zero IntersectionObserver effects).
import type { CSSProperties } from "react";
import { Spinner } from "../conversation/icons";

export const OLDER_SPINNER_BOX = 32;

export function OlderLoadingMark({ label, style }: { label: string; style?: CSSProperties }) {
  return (
    <output className="acpmux-older-loading" aria-label={label} style={style}>
      <Spinner size={16} loading />
    </output>
  );
}
