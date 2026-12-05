// The chat switch motion (chatSwitch.ts, experiment `chat-switch-motion`, off by default) on the
// anchored list: opening another chat plays its rows, title and Session Info in as one movement, on
// the first frame its rows draw. Not the page's first chat, nor an empty chat's first send.
//
// Call it after the effect that hands the engine each commit's frame, so the play picks the rows on
// screen, and before the cold open's fade: a chat the play draws takes no fade (`byPlay`).
// The play moves transform and opacity only: the rows' places (`top`) stay the engine's.

import { useLayoutEffect, useRef, useState } from "react";
import { experimentArm } from "../../../experiments/experiment";
import { type ChatSwitchPlay, playChatSwitch } from "../chatSwitch";
import { chatSwitchMotion } from "../chatSwitch.experiment";

/**
 * Plays a switch to another chat on the first frame that draws its rows. A play ends on its own; the
 * next one starts each part from where it is drawn, and an unmount cancels it.
 *
 * `byPlay` says, to a layout effect after this hook's, whether this commit's rows are a switch's:
 * drawn by the play, or still waited for by one.
 */
export function useChatSwitch(
  scroller: React.RefObject<HTMLElement | null>,
  view: { sessionId: string | undefined; hasRows: boolean; coldOpen: number | undefined },
): React.RefObject<boolean> {
  const { sessionId, hasRows, coldOpen } = view;
  // Read once per transcript: a change applies on reload.
  const [arm] = useState(() => experimentArm(chatSwitchMotion));
  const from = useRef(sessionId);
  const pending = useRef(false);
  const byPlay = useRef(false);
  const play = useRef<ChatSwitchPlay | undefined>(undefined);
  useLayoutEffect(() => {
    if (arm === "off" || from.current === sessionId) return;
    // A chat with no rows and none coming (no cold open) is empty: its first send is not a switch.
    pending.current = from.current !== undefined && sessionId !== undefined && (hasRows || coldOpen !== undefined);
    from.current = sessionId;
  }, [arm, sessionId, hasRows, coldOpen]);
  // Every commit: what the effects after this one read is this commit's.
  useLayoutEffect(() => {
    byPlay.current = pending.current;
  });
  useLayoutEffect(() => {
    if (!pending.current || !hasRows) return;
    pending.current = false;
    play.current = playChatSwitch(scroller.current, arm, play.current);
  }, [scroller, arm, sessionId, hasRows]);
  useLayoutEffect(
    () => () => {
      play.current?.stop();
      play.current = undefined;
    },
    [],
  );
  return byPlay;
}
