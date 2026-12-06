// Focused UI helper components for ChatTimeline: provider shell and jump button overlay.
import type React from "react";
import { MessageScrollerButton } from "../../../ui/chat/MessageScroller";
import { FindReveal } from "../conversation/chatFind";
import { GuestActionsBoundary } from "../conversation/GuestActionsBoundary";
import { LiveLinePulseContext } from "../conversation/liveLinePulse";
import { RetryTargetContext } from "../conversation/turnActions";
import type { TranscriptNeedsYou } from "../needsYou/JumpPill";
import { PromptMarksSession } from "../threadMinimap/promptMarks";
import { JumpToLatest, JumpUp } from "./JumpButtons";

export function TimelineProviders({
  readOnly,
  sessionId,
  retryTarget,
  livePulse,
  findReveal,
  children,
}: {
  readOnly: boolean;
  sessionId?: string;
  retryTarget: React.ContextType<typeof RetryTargetContext>;
  livePulse: React.ContextType<typeof LiveLinePulseContext>;
  findReveal: React.ContextType<typeof FindReveal>;
  children: React.ReactNode;
}) {
  const inner = (
    <PromptMarksSession.Provider value={sessionId}>
      <RetryTargetContext.Provider value={retryTarget}>
        <LiveLinePulseContext.Provider value={livePulse}>
          <FindReveal.Provider value={findReveal}>{children}</FindReveal.Provider>
        </LiveLinePulseContext.Provider>
      </RetryTargetContext.Provider>
    </PromptMarksSession.Provider>
  );
  return readOnly ? <GuestActionsBoundary>{inner}</GuestActionsBoundary> : inner;
}

export function TimelineJumpControls({
  showJumpUp,
  working,
  needsYou,
  dockSpace,
  onJumpUp,
  onJumpLatest,
}: {
  showJumpUp: boolean;
  working: boolean;
  needsYou?: TranscriptNeedsYou;
  dockSpace: number;
  onJumpUp: () => void;
  onJumpLatest: (focused: boolean) => void;
}) {
  return (
    <MessageScrollerButton>
      {({ shown }) => (
        <>
          {showJumpUp && <JumpUp shown={shown} back={false} lift={dockSpace} onJump={onJumpUp} />}
          <JumpToLatest shown={shown} working={working} needsYou={needsYou} lift={dockSpace} onJump={onJumpLatest} />
        </>
      )}
    </MessageScrollerButton>
  );
}
