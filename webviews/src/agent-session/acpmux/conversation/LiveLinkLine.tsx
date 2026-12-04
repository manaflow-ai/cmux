// The live line's words while the chat's machine link is down (reconnectingLine.ts): Thinking.tsx and
// WorkingFor.tsx draw the same. A link on its way shimmers and counts how long it has tried; a waking
// machine shimmers; a link that ended says why it cannot reach the machine, plainly, with the time
// until the app connects it again on its own (cmux#74023). Nothing here asks the person to retry.
import { useContext } from "react";
import { useConnectionQuiet } from "../../../ui/lasting";
import { usePageNow } from "../../../ui/pageClock";
import { useT } from "../i18n";
import { LiveShimmer } from "./LiveShimmer";
import { LiveLinkProgressContext } from "./reconnectingLine";
import { formatDuration } from "./turns";

export function LiveLinkLine({ label, className }: { label: string; className: string }) {
  const t = useT();
  const progress = useContext(LiveLinkProgressContext);
  const failed = progress?.failed === true;
  // The countdown to the app's own retry is a connection state the person can do nothing about: it
  // shows once the ended link has lasted CONNECTION_QUIET_MS (ui/lasting.ts), so a redial that
  // works at once never counts down (scripts/cmux-next/check-connection-notices.py).
  const countsDown = useConnectionQuiet(failed);
  const retryAt = failed && countsDown ? progress?.retryAt : undefined;
  const since = failed ? undefined : progress?.since;
  const now = usePageNow(retryAt !== undefined || since !== undefined);
  if (failed) {
    const left = retryAt === undefined ? undefined : Math.max(0, retryAt - now);
    return (
      <output className={className} data-link-failed="">
        <span className="cv-worked__label cv-link-line__words selectable">{label}</span>
        {left !== undefined && (
          <span className="cv-worked__time">
            {left >= 1000 ? t("liveLine.retryingIn", { time: formatDuration(left) }) : t("liveLine.retrying")}
          </span>
        )}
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
