// The attached chat's presence, live, outside the pane's snapshot: a teammate opening the chat or
// typing redraws only the header faces and the typing line, never the transcript (the snapshot
// listener rebuilds the whole pane). The direct client sets it (direct.ts `presence`) with the chat
// it is for, and it draws only over that chat: during a switch the next chat attaches before the
// pane shows it. A room's strip (RFD 0141), when the daemon sends one, draws in place of the
// viewing and typing lists. A snapshot's own `presence` (a gallery fixture) draws while no client has set one.
import { useSyncExternalStore, memo } from "react";
import { ActivityLine, PresenceStack, StripStack, TypingLine } from "./Faces";
import type { ChatPresence } from "./participants";
import { shownPresence } from "./livePresenceModel";
type Props = { sessionId?: string; fallback?: ChatPresence };

const useShown = ({ sessionId, fallback }: Props) => {
  const shown = useSyncExternalStore(shownPresence.subscribe, shownPresence.get, shownPresence.get);
  if (!shown) return fallback;
  return shown.sessionId === sessionId ? shown.presence : undefined;
};

export const useHasLivePresence = (props: Props): boolean => Boolean(useShown(props)?.viewing?.length);

/// Who else has the chat open, in the header.
function LivePresenceStackView(props: Props) {
  const presence = useShown(props);
  if (presence?.strip) return <StripStack strip={presence.strip} />;
  return presence ? <PresenceStack viewing={presence.viewing} /> : null;
}

/// Who else types, over the composer.
function LiveTypingLineView(props: Props) {
  const presence = useShown(props);
  if (presence?.strip) return <ActivityLine strip={presence.strip} />;
  return presence ? <TypingLine typing={presence.typing} /> : null;
}

// The pane draws again on every streamed token (its snapshot is new each time); these take no props that change
// with it, so they draw only when their own props or state do (bench/transcript-scroll-roundtrip.bench.ts, STREAM=1).
export const LivePresenceStack = memo(LivePresenceStackView);
export const LiveTypingLine = memo(LiveTypingLineView);
