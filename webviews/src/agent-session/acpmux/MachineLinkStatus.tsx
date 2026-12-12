import { useState } from "react";
import { useLinkDownSaid } from "./afterDelay";
import { useLinkRedial } from "./useLinkRedial";
import { useT } from "./i18n";
import { linkWords } from "./linkWords";
import { useMachineLink } from "./machineLink";
import type { PeerLink } from "./peerLink";
import "./machineLinkStatus.css";

/// How the row draws a link that is not connected (gallery `agent-pane.machine-link`): the state's
/// word alone (`words`), the machine's name before it (`named`, shipped: a chat's machine is named
/// where its link is said, as the sidebar header names it), or only the dot, with the words in its
/// tooltip (`dot`), or no dot at all: only the named words while a link needs saying (`bare`, the
/// composer footer's since the status dot left it; Leo, 2026-11-30: "why have you not removed this
/// yellow dot green red dot thing yet").
export type MachineLinkLook = "dot" | "words" | "named" | "bare";

/// The link of the machine a chat on another machine runs on, in the composer's quiet row (Leo,
/// 2026-10-28: "you just get a little green dot ... as if you were working on your own computer,
/// but now it's remote"). Connected is the dot alone, and so is a link connecting or reconnecting on
/// its own (Leo, 2026-11-24); down names the machine and its state in the danger ink, while the row
/// asks acpmux to redial it on its own (`onReconnect`, on the shared backoff, autoRetry.ts): no
/// Reconnect button, since redialing is no one's decision (Leo, 2026-11-22: "vacuous decisions like
/// that should be just done"). A reason acpmux knows (a refused sign-in, an update, this Mac's
/// network) is said. A chat on this Mac draws nothing (`link` null). A machine the person disconnected
/// (the app's `personDisconnected`: an SSH host whose Disconnect stands) says the app's `detail` at once,
/// which name the computer and where its Connect is: the app connects it again only when the person
/// asks (R13: a chat's reconnect undid the Disconnect).
///
/// One element from the first frame to the last, after the mode chip: the words grow from the
/// dot and fade in, so the model chip and the ring (anchored at the row's end) never move, and
/// coming back fades the words out, leaving the dot.
export function MachineLinkStatus({
  link,
  look = "named",
  onReconnect,
  quietMs,
}: {
  link: PeerLink | null;
  look?: MachineLinkLook;
  /// How long a link that comes back on its own stays unsaid (afterDelay.ts `LINK_DOWN_SAID_MS`); the
  /// gallery passes 0 to draw each state at once.
  quietMs?: number;
  onReconnect?(link: PeerLink): Promise<unknown> | void;
}) {
  const t = useT();
  const app = useMachineLink();
  const disconnected =
    link !== null && link.link === "offline" && !link.stuck && app?.personDisconnected ? app.detail : undefined;
  useLinkRedial(link, onReconnect);
  // Automatic connecting/reconnecting never needs a progress line (Leo, 2026-11-16: "pls no messages
  // like this"). An offline link is said only after the existing ten-second bound. A refused sign-in
  // or an update the machine needs (`stuck`) needs a person, so it is said at once.
  const waits = link !== null && link.link !== "connected" && !link.stuck && !disconnected;
  const due = useLinkDownSaid(waits, link?.since, quietMs);
  // A link still dialing that needs no person is the plain dot however long it takes (Leo, 2026-11-24:
  // "all the connecting... indicators and the graying out of workspaces, nah let's not do that. let's
  // just keep optimistically connecting"): no spinner, no Connecting or Reconnecting. A link down
  // (offline) still says so past the bound while it is redialed; a refused sign-in or an update at once.
  const onItsWay = link !== null && link.link === "connecting" && !link.why && !link.stuck;
  const quiet = onItsWay || (waits && !due);
  // The last words said, kept while they fold away on a link that came back, so the fold-out shows
  // what was said rather than "Connected" (state derived during render, not in an effect).
  const words = disconnected ?? (link ? linkWords(link, t) : "");
  const said = link !== null && link.link !== "connected" && !quiet && look !== "dot";
  // The app's words name the computer themselves: no name before them.
  const name = link && !disconnected ? link.machine : "";
  const [shown, setShown] = useState({ words, name });
  if (said && (shown.words !== words || shown.name !== name)) setShown({ words, name });
  if (!link) return null;
  const label = quiet ? name : disconnected ? words : `${name} · ${words}`;
  return (
    <output
      className="acpmux-machine-link"
      data-link={link.link}
      data-look={look}
      data-said={said ? "" : undefined}
      data-quiet={quiet ? "" : undefined}
      aria-live="polite"
      aria-label={label}
      // tooltip-allow: names the machine and its link where the row draws only the dot.
      title={said || look === "bare" ? undefined : label}
    >
      {look !== "bare" && (
        <span className="acpmux-machine-link-mark" aria-hidden="true">
          <span className="acpmux-machine-link-dot" />
        </span>
      )}
      {look !== "dot" && (
        // Folds open from the dot and closed into it (grid track 0fr to 1fr) while it fades.
        <span className="acpmux-machine-link-fold">
          <span className="acpmux-machine-link-words">
            <span aria-hidden="true" className="acpmux-machine-link-said">
              {(look === "named" || look === "bare") && <span className="acpmux-machine-link-name">{shown.name}</span>}
              <span className="acpmux-machine-link-state">{shown.words}</span>
            </span>
          </span>
        </span>
      )}
    </output>
  );
}
