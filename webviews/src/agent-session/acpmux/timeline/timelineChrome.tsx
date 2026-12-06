// Pure React chrome components for ChatTimeline (component-only exports for Fast Refresh).
import type React from "react";
import { MessageScrollerButton } from "../../../ui/chat/MessageScroller";
import { ChatFindBar } from "../conversation/ChatFindBar";
import { FindReveal, type ChatFind } from "../conversation/chatFind";
import { GuestActionsBoundary } from "../conversation/GuestActionsBoundary";
import { LiveLinePulseContext } from "../conversation/liveLinePulse";
import { UnreadBanner } from "../conversation/SinceDivider";
import { RetryTargetContext } from "../conversation/turnActions";
import { WaitSpinner } from "../conversation/WaitSpinner";
import type { AcpmuxRow } from "../model";
import type { TranscriptNeedsYou } from "../needsYou/JumpPill";
import { PANE_MARK_DELAY_MS } from "../paneLoadingTiming";
import { PromptMarksSession } from "../threadMinimap/promptMarks";
import { JumpToLatest, JumpUp } from "./JumpButtons";
import { OlderLoadingMark } from "./OlderLoadingMark";

export function TimelineShellTopChrome({
  corner,
  unreadRow,
  sinceKey,
  firstNewAt,
  onJumpToSince,
}: {
  corner?: React.ReactNode;
  unreadRow?: AcpmuxRow;
  sinceKey?: string;
  firstNewAt?: number;
  onJumpToSince?: () => void;
}) {
  return (
    <>
      {corner && (
        <div className="acpmux-view-corner acpmux-timeline-corner" data-zone="top-end">
          {corner}
        </div>
      )}
      {unreadRow?.since && sinceKey && onJumpToSince && (
        <UnreadBanner
          mark={sinceKey}
          turns={unreadRow.since.turns}
          firstNewAt={firstNewAt ?? unreadRow.at}
          onJump={onJumpToSince}
        />
      )}
    </>
  );
}

export function TimelineViewportChrome({
  find,
  showEmptyLoader,
  loadingLabel,
  showOlderSpinner,
  loadingOlderLabel,
  topInset,
}: {
  find?: ChatFind;
  showEmptyLoader: boolean;
  loadingLabel: string;
  showOlderSpinner: boolean;
  loadingOlderLabel: string;
  topInset: number;
}) {
  return (
    <>
      {find?.open && <ChatFindBar find={find} />}
      {showEmptyLoader && (
        <output className="acpmux-transcript-loading" aria-label={loadingLabel}>
          <WaitSpinner size={20} loading delayMs={PANE_MARK_DELAY_MS} />
        </output>
      )}
      {showOlderSpinner && <OlderLoadingMark label={loadingOlderLabel} style={{ top: topInset + 4 }} />}
    </>
  );
}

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
