import { createContext, type ReactNode, useContext } from "react";
import "./hostFoot.css";

/// The agent service's own status, in the composer's quiet row instead of over the transcript (Leo,
/// 2026-11-22, on the "agent service" waits: "it overlays and overlaps with text because it's in a place
/// where it is capable of doing that ... they should've just been in an unobtrisive spot say near the
/// bottom of the composer"). Before, the chip ("Restoring sessions…", "Reconnecting…") and the failure
/// line (Restart, Retry, Details) were drawn out of flow over the transcript's last pixels above the
/// composer (HostLineSlot), so they sat on top of the last message's text. The quiet row is always drawn
/// and has room between the mode and the model, so the status fades in there and moves no row.
///
/// No dot (Leo, 2026-11-30: "why have you not removed this yellow dot green red dot thing yet"): words
/// only, muted, as the remote machine link in the same row (MachineLinkStatus `bare`). Hover gives the
/// whole sentence (its tooltip); Details opens acpmux's own words in a small card over the composer and
/// a second click closes it.
///
/// App.tsx provides the pane's host status around its composer; the composer's quiet row draws it
/// (Composer.tsx). Through context so the composer, whose props are compared, is not drawn again when
/// only the host status changes. A composer with no provider (New Tab, a subagent's relay) draws nothing.
export const HostFootStatus = createContext<ReactNode>(null);

export function HostFoot() {
  const status = useContext(HostFootStatus);
  if (status === null || status === undefined || status === false) return null;
  return (
    <span className="acpmux-host-foot" data-host-foot>
      {status}
    </span>
  );
}
