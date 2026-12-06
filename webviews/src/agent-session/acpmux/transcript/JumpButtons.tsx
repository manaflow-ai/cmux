import React, { useMemo, useRef, useState } from "react";
import { useT } from "../i18n";
import { FisheyeFilters } from "../../../ui/glass/Fisheye";
import { leaveOnScreenRef } from "../../../ui/tabReach";
import { ArrowDown } from "../conversation/icons";
import { Slot } from "../../../slots/Slot";
import { jumpToBottomSlot } from "../../../slots/jumpToBottom";
import { type TranscriptNeedsYou, NeedsYouPill } from "../needsYou/JumpPill";
import { experimentArm } from "../../../experiments/experiment";
import { jumpPairLook } from "../jumpPair.experiment";
import { JumpDots } from "../conversation/JumpDots";
import { useThinkingLook } from "../conversation/thinkingLook";
import { ThinkingGlyph } from "../conversation/ThinkingGlyph";
import { useLiveGlyphTrigger } from "../conversation/thinkingGlyphModel";
import { arrivalsAfter, arrivalsMark, useUnreadBar } from "../conversation/unreadBar";
import { newMessagesLabel } from "../conversation/newMessagesLabel";
import type { AcpmuxRow } from "../model";

/// Jump to latest's diameter, CSS px (conversation.css .acpmux-jump-latest): its fisheye filter is
/// drawn for it (ui/glass/Fisheye.tsx).
const JUMP_LATEST_SIZE = 32;

/// Jump to latest: a glass control centered above the composer, shown while the reader is scrolled up
/// from the latest message (ChatGPT and Codex style). Its look is the `jump-pair-look` experiment
/// (jumpPair.experiment.ts, jumpPair.css): a frosted disc by default (Leo 2026-11-12, of the fisheye
/// disc: "a little bit strange-looking"); the `lens` arm keeps the fisheye that magnifies the
/// transcript under it (Leo 2026-10-21: "I want more fisheye!"). Its mark is the `chat.jumpToBottom` theme slot:
/// the default variant stays a static arrow while the agent works (the shared transcript spinner shows the work),
/// and a theme's variant may move while `working`. It stays mounted while
/// hidden (inert) so it fades out as it fades in (conversation.css).
/// Messages that arrive below while it shows make it a labeled pill, "3 new messages" and the arrow,
/// on an unread-bar arm that counts them (conversation/unreadBar.ts `arrivals`; Lawrence, 2026-12-05:
/// "think of how to manage scroll here as well"). The count starts at the latest row when the reader
/// left the bottom, counts only what there is to read (sinceNews.ts `isNews`), and is read only when
/// the rows change, never per scroll frame.
export function JumpToLatest({
  shown,
  working,
  onJump,
  lift,
  needsYou,
  rows,
  sessionId,
}: {
  shown: boolean;
  working: boolean;
  /// The transcript's rows and chat, for the arrivals count; without them the button never counts.
  rows?: readonly AcpmuxRow[];
  sessionId?: string;
  /// Open asks (needsYou/JumpPill.ts): the button becomes the Needs your input pill.
  needsYou?: TranscriptNeedsYou;
  /// The bottom stack's height over the transcript's foot: the button sits above it.
  lift: number;
  /// `focused`: the button had keyboard focus, which it loses when it hides at the latest message.
  onJump: (focused: boolean) => void;
}) {
  const t = useT();
  const [look] = useState(() => experimentArm(jumpPairLook));
  // The lens look is a disc its filter is drawn for (FisheyeFilters): it keeps the arrow alone.
  const counted = useUnreadBar().arrivals && look !== "lens" ? rows : undefined;
  // The newest news row when the button came (the reader left the bottom), per chat (unreadBar.ts
  // `arrivalsMark`): a chat switch with the button up marks the new chat's, and a chat with no news
  // row yet marks again once one comes. Kept in render, idempotent.
  const mark = useRef<{ sessionId: string | undefined; rowId: string | undefined } | undefined>(undefined);
  if (!shown || counted === undefined) mark.current = undefined;
  else if (mark.current === undefined || mark.current.sessionId !== sessionId || mark.current.rowId === undefined)
    mark.current = { sessionId, rowId: arrivalsMark(counted) };
  const markId = mark.current?.rowId;
  const arrivals = useMemo(
    () => (counted !== undefined && markId !== undefined ? arrivalsAfter(counted, markId) : 0),
    [counted, markId],
  );
  // A look's working dots (thinkingLook.ts `jumpButton: "dots"`, off by default), or its thinking glyph
  // (`jumpButton: "glyph"`, at `glyphSize` points a dot; #47525): drawn over the arrow's cell while the
  // agent works; the arrow comes back on hover and focus (JumpDots.css, ThinkingGlyph.css).
  const thinking = useThinkingLook();
  const glyphTrigger = useLiveGlyphTrigger();
  const glyph = working && thinking.jumpButton === "glyph" ? thinking.glyph : null;
  const dots = working && (thinking.jumpButton === "dots" || glyph !== null);
  if (needsYou && needsYou.count > 0) return <NeedsYouPill {...needsYou} shown={shown} lift={lift} onJump={onJump} />;
  const jumpLabel = t(working ? "transcript.jumpLatestWorking" : "transcript.jumpLatest");
  const arrived = arrivals > 0 ? newMessagesLabel(t, arrivals) : undefined;
  const label = arrived !== undefined ? `${arrived}, ${jumpLabel}` : jumpLabel;
  const lens = look === "lens";
  return (
    <>
      {lens && <FisheyeFilters size={JUMP_LATEST_SIZE} />}
      <button
        type="button"
        ref={leaveOnScreenRef}
        className={lens ? "ui-glass ui-glass-fisheye acpmux-jump-latest" : "ui-glass acpmux-jump-latest"}
        data-look={look}
        data-shown={shown ? "" : undefined}
        // The count, for styles (any value) and the gallery play that waits on it.
        data-arrivals={arrived !== undefined ? String(arrivals) : undefined}
        data-working-dots={dots ? "" : undefined}
        // Its keyboard focus is its own wash over the glass (conversation.css), not the shared one,
        // whose `box-shadow: none` took the glass's rim and shadow away while it was focused.
        data-focus-ring="none"
        style={lift > 0 ? ({ "--acpmux-dock-space": `${lift}px` } as React.CSSProperties) : undefined}
        aria-label={label}
        // tooltip-allow: the arrow says nothing by itself; working state is carried by the shared spinner in the transcript.
        title={label}
        // Hidden, it is inert: out of the tab order and the accessibility tree while it fades out.
        inert={!shown}
        // A click does not focus a button in WebKit, so focus on it means Return or Space.
        onClick={(event) => onJump(event.currentTarget === document.activeElement)}
      >
        {/* The mark is a theme slot (schemas/theme/slots.json `chat.jumpToBottom`): its default variant
            draws exactly the static arrow this button drew before. */}
        <Slot slot={jumpToBottomSlot} props={{ shown, working }} />
        {glyph ? (
          <ThinkingGlyph
            className="cv-jump-glyph"
            doc={glyph}
            trigger={glyphTrigger}
            size={thinking.glyphSize > 0 ? thinking.glyphSize : undefined}
          />
        ) : (
          dots && <JumpDots />
        )}
        {arrived !== undefined ? (
          <span className="acpmux-jump-latest__label">{arrived}</span>
        ) : (
          look === "labeled" && <span className="acpmux-jump-latest__label">{t("transcript.jumpLatest")}</span>
        )}
      </button>
    </>
  );
}

/// Jump up (jumpUp.ts): Jump to latest's companion in the bottom-center zone (overlayLayout.ts,
/// jumpPair.css): the same glass, look, size and fade, its arrow up, never shown with Jump to latest.
/// It goes to where the reader left off (the unread "New" line, else where they went idle once a
/// screen of new content came in) while that place is off screen; pressed, it holds where the view
/// was, and Esc goes back there.
export function JumpUp({
  shown,
  back,
  onJump,
  lift,
}: {
  shown: boolean;
  back: boolean;
  onJump: () => void;
  lift: number;
}) {
  const t = useT();
  const label = t(back ? "transcript.jumpBack" : "transcript.jumpUp");
  const [look] = useState(() => experimentArm(jumpPairLook));
  // The single look draws Jump to latest alone; where Jump up would go (and its Esc back) is unchanged.
  if (look === "single") return null;
  return (
    <button
      type="button"
      className="ui-glass acpmux-jump-latest acpmux-jump-up"
      data-look={look}
      data-shown={shown ? "" : undefined}
      data-back={back ? "" : undefined}
      data-focus-ring="none"
      style={lift > 0 ? ({ "--acpmux-dock-space": `${lift}px` } as React.CSSProperties) : undefined}
      aria-label={label}
      // tooltip-allow: an arrow, with its label only in the labeled look.
      title={label}
      inert={!shown}
      onClick={onJump}
    >
      <span className="acpmux-jump-latest__arrow" aria-hidden="true">
        <ArrowDown size={14} />
      </span>
      {look === "labeled" && <span className="acpmux-jump-latest__label">{label}</span>}
    </button>
  );
}
