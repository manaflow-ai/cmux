// Jump to latest and Jump up buttons built on cmux's ui/Button + ui/Tooltip with glass surface slots.
import React, { useState } from "react";
import { useT } from "../i18n";
import { Button } from "../../../ui/Button";
import { Tooltip } from "../../../ui/Tooltip";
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

const JUMP_LATEST_SIZE = 32;

export function JumpToLatest({
  shown,
  working,
  onJump,
  lift,
  needsYou,
}: {
  shown: boolean;
  working: boolean;
  needsYou?: TranscriptNeedsYou;
  lift: number;
  onJump: (focused: boolean) => void;
}) {
  const t = useT();
  const [look] = useState(() => experimentArm(jumpPairLook));
  const thinking = useThinkingLook();
  const glyphTrigger = useLiveGlyphTrigger();
  const glyph = working && thinking.jumpButton === "glyph" ? thinking.glyph : null;
  const dots = working && (thinking.jumpButton === "dots" || glyph !== null);
  if (needsYou && needsYou.count > 0) return <NeedsYouPill {...needsYou} shown={shown} lift={lift} onJump={onJump} />;
  const label = t(working ? "transcript.jumpLatestWorking" : "transcript.jumpLatest");
  const lens = look === "lens";
  return (
    <>
      {lens && <FisheyeFilters size={JUMP_LATEST_SIZE} />}
      <Tooltip label={label} side="top" disabled={!shown || typeof getComputedStyle !== "function"}>
        <Button
          bare
          ref={leaveOnScreenRef}
          className={lens ? "ui-glass ui-glass-fisheye acpmux-jump-latest" : "ui-glass acpmux-jump-latest"}
          data-look={look}
          data-shown={shown ? "" : undefined}
          data-working-dots={dots ? "" : undefined}
          data-focus-ring="none"
          style={lift > 0 ? ({ "--acpmux-dock-space": `${lift}px` } as React.CSSProperties) : undefined}
          aria-label={label}
          title={label}
          inert={!shown}
          onClick={(event) => onJump(event.currentTarget === document.activeElement)}
        >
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
          {look === "labeled" && <span className="acpmux-jump-latest__label">{t("transcript.jumpLatest")}</span>}
        </Button>
      </Tooltip>
    </>
  );
}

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
  if (look === "single") return null;
  return (
    <Tooltip label={label} side="top" disabled={!shown || typeof getComputedStyle !== "function"}>
      <Button
        bare
        className="ui-glass acpmux-jump-latest acpmux-jump-up"
        data-look={look}
        data-shown={shown ? "" : undefined}
        data-back={back ? "" : undefined}
        data-focus-ring="none"
        style={lift > 0 ? ({ "--acpmux-dock-space": `${lift}px` } as React.CSSProperties) : undefined}
        aria-label={label}
        title={label}
        inert={!shown}
        onClick={onJump}
      >
        <span className="acpmux-jump-latest__arrow" aria-hidden="true">
          <ArrowDown size={14} />
        </span>
        {look === "labeled" && <span className="acpmux-jump-latest__label">{label}</span>}
      </Button>
    </Tooltip>
  );
}
