// The live line's words while the chat's machine link is down (reconnectingLine.ts): Thinking.tsx and
// WorkingFor.tsx draw the same. A link on its way shimmers and counts how long it has tried; a waking
// machine shimmers; a link that ended says why it cannot reach the machine, plainly, with the time
// until the app connects it again on its own (cmux#74023). Nothing here asks the person to retry, so
// every word it draws, the countdown's too, comes from the hook that holds the line until the link has
// been down the shared bound (reconnectingLine.ts `useLiveReconnectingLabel`, `liveLinkShows`).
import { useContext } from "react";
import { usePageNow } from "../../../ui/pageClock";
import { LiveShimmer } from "./LiveShimmer";
import { LiveLinkProgressContext } from "./reconnectingLine";
import { formatDuration } from "./turns";

export function LiveLinkLine({ label, className }: { label: string; className: string }) {
  const progress = useContext(LiveLinkProgressContext);
  const failed = progress?.failed === true;
  const retryAt = failed ? progress?.retryAt : undefined;
  const retryWords = failed ? progress?.retryWords : undefined;
  const since = failed ? undefined : progress?.since;
  const now = usePageNow(retryAt !== undefined || since !== undefined);
  if (failed) {
    const left = retryAt === undefined ? undefined : Math.max(0, retryAt - now);
    return (
      // tooltip-allow: why the link ended, in the app's words, beside the line that says it cannot reach the machine
      <output className={className} data-link-failed="" title={progress?.detail}>
        <span className="cv-worked__label cv-link-line__words selectable">{label}</span>
        {left !== undefined && retryWords && <span className="cv-worked__time">{retryWords(left)}</span>}
      </output>
    );
  }
  return (
    <output className={`${className} is-shimmer`} data-reconnecting="">
      <span className="cv-shimmer__row">
        <LiveShimmer label={label} />
      </span>
      {since !== undefined && <span className="cv-worked__time">{formatDuration(Math.max(0, now - since))}</span>}
    </output>
  );
}
