// The hat over the composer (SubagentTray.tsx), tucked away: its one line folded further, to
// nothing (Leo, 2026-11-04: "what if you wanted to collapse that one line? ... at the top of the
// middle ... some sort of little thing that's like ... a special kind of chevron ... if you hover
// around that range, when it's completely almost like, yeah, hidden, then you can hover around that,
// the top of the composer, and then you can click that to like unleash the hat"). It takes no height
// in the bottom stack: a strip on the composer's top edge shows a faint up chevron, a drawer's pull
// tab, that brightens on hover or keyboard focus, and a click brings the hat back (`agentPane.display.trayTucked`,
// chatDisplay.ts). The hat's own chevron, the palette, the CLI and MCP tuck it away again.
//
// Tucked, the tab still flags what needs the person, so tucking hides the noise and never a question
// an agent asked: a dot while something waits on them, else a small count of what runs (Leo said "Yes"
// on 2026-11-04 to "the tucked state, the hover tab with its dot or count"). A click brings the hat
// back folded to its one line; Option-click brings it back opened. The handle sits at the left, the
// middle or the right of the composer's top edge (`agentPane.display.trayHandle`; Leo: "I also wonder
// if we'd want the grabber/dogear/whatever design thing on maybe the left… or the right…").
//
// While nothing runs the hat is just the chevron, centred on the composer; when something runs it
// grows into chevron and count about that centre, and shrinks back when the count clears (Leo,
// 2026-11-07: "if there's no running work, it should just be centered, right? But when there is a
// number, it can, like, you know, grow into that."). One state transition (design/motion.md): the
// count's slot is in the pill from the first frame, and its width and opacity, on one clock, move the
// pill's width, the chevron's place and the count together. Leaving, the slot keeps the last mark
// until its own transition ends, then it goes, so idle keeps no count and no room for one. The motion
// gate (`data-cmux-motion`, WebTheme) ends the transitions at once, and then the mark goes in the
// same frame. Arms in composerHat.experiment.ts.
//
// The count is the real one, never "99+" (Leo, 2026-11-22: "this can probably afford to show more
// than 99 numbers. and have better animations for transitioning between numbers and digit
// lengths."): 128, then 1.2k (trayPullTabModel.ts), its digits rolling as it changes (HatCount.tsx,
// hatCount.experiment.ts). A digit gained or lost eases the slot's width, so the pill grows about its
// own anchor (its centre, or its corner's side when it stands at a side) and nothing beside it moves.
// What it counts: the hat's lines that run now (pullTabCounts). What ended is never counted; it
// lingers in the open hat a while and then expires (trayLinger.ts).
import React, { useEffect, useLayoutEffect, useRef, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { experimentArm } from "../../../experiments/experiment";
import { setTrayTucked, type TrayHandleSide } from "../chatDisplay";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { NeedsYouMark } from "../needsYou/NeedsYouMark";
import { composerHatLook } from "./composerHat.experiment";
import { rememberTrayOpen } from "./trayFoldMemory";
import { HatCount } from "./HatCount";
import { hatCountMotion } from "./hatCount.experiment";
import { pullTabCountText, pullTabCountWidth } from "./trayPullTabModel";

/// What the hat shows past its chevron: the needs-you dot or the running count.
type PullMark = { kind: "dot" } | { kind: "count"; text: string; value: number };

const sameMark = (a: PullMark | undefined, b: PullMark | undefined) =>
  a?.kind === b?.kind && (a?.kind !== "count" || a.text === (b as { text: string }).text);

/// The slot's width past the chevron: the needs-you mark's size, or one tabular digit (`ch` in the count's own
/// font, subagents.css) per character (half one for a decimal point, pullTabCountWidth), so a tick
/// from 3 to 4 keeps the width and 9 to 10 eases it.
const markWidth = (mark: PullMark | undefined): string | undefined =>
  mark === undefined
    ? undefined
    : mark.kind === "dot"
      ? "var(--acpmux-tray-pull-dot)"
      : `${pullTabCountWidth(mark.text)}ch`;

export function TrayPullTab({
  chat,
  waiting,
  running,
  side,
  quiet = false,
  capped = false,
}: {
  /// The chat whose hat comes back: the click sets how it opens (trayFoldMemory.ts).
  chat: string | undefined;
  /// Lines that wait on the person: the tab shows a dot.
  waiting: number;
  /// Lines that run: with none waiting, the tab shows their count.
  running: number;
  side: TrayHandleSide;
  /// The quiet look (hatPillPlace.experiment.ts `quiet`): no glass slab, the chevron and count in
  /// muted ink in the gap of the composer's top line.
  quiet?: boolean;
  /** The gallery's before: the count capped at "99+" and swapped in one frame. */
  capped?: boolean;
}) {
  const t = useT();
  const [look] = useState(() => experimentArm(composerHatLook));
  const [motion] = useState(() => experimentArm(hatCountMotion));
  const target: PullMark | undefined =
    waiting > 0
      ? { kind: "dot" }
      : running > 0
        ? { kind: "count", text: capped && running > 99 ? "99+" : pullTabCountText(running), value: running }
        : undefined;
  // The mark drawn: the target, or while leaving the last one, kept until the slot's transition ends.
  const [kept, setKept] = useState(target);
  if (target !== undefined && !sameMark(kept, target)) setKept(target);
  const mark = target ?? kept;
  const leaving = target === undefined && kept !== undefined;
  const slot = useRef<HTMLSpanElement>(null);
  // Nothing to wait for (motion off, a hidden page, no change drawn yet): the mark goes this frame.
  // Reading the slot's animations flushes its style, so a transition that starts is seen here.
  useLayoutEffect(() => {
    if (leaving && !slot.current?.getAnimations().some((animation) => animation.playState === "running"))
      setKept(undefined);
  }, [leaving]);
  // The gap in the composer's line under the pill (subagents.css "The line stops at the hat") moves
  // on the slot's clock only once the pill has been drawn: a tab that mounts already showing a count
  // (the hat tucked while work runs) has its slot at full width at once, so its gap lands at once too.
  const [drawn, setDrawn] = useState(false);
  useEffect(() => {
    const doc = slot.current?.ownerDocument ?? (typeof document === "undefined" ? undefined : document);
    let frame: number | undefined;
    let settled = false;
    const schedule = () => {
      if (settled || frame !== undefined || isPageHidden(doc)) return;
      frame = requestAnimationFrame(() => {
        frame = undefined;
        if (settled || isPageHidden(doc)) return;
        frame = requestAnimationFrame(() => {
          frame = undefined;
          if (settled || isPageHidden(doc)) return;
          settled = true;
          setDrawn(true);
        });
      });
    };
    const stopVisibility =
      doc && typeof doc.addEventListener === "function"
        ? onPageVisibilityChange((hidden) => {
            if (hidden) {
              if (frame !== undefined) {
                cancelAnimationFrame(frame);
                frame = undefined;
              }
            } else {
              schedule();
            }
          }, doc)
        : () => {};
    schedule();
    return () => {
      settled = true;
      stopVisibility();
      if (frame !== undefined) cancelAnimationFrame(frame);
    };
  }, []);
  const settle = (event: React.TransitionEvent<HTMLSpanElement>) => {
    if (leaving && event.target === event.currentTarget) setKept(undefined);
  };
  let label = t("tray.untuck");
  if (waiting > 0) {
    const waitingText = t("summary.subagents.waiting", { n: waiting });
    if (waitingText) label = label ? `${label} · ${waitingText}` : waitingText;
  }
  if (running > 0) {
    const runningText = t("summary.subagents.running", { n: running });
    if (runningText) label = label ? `${label} · ${runningText}` : runningText;
  }
  return (
    <div
      className="acpmux-tray-pull"
      data-side={side}
      data-hat={look}
      data-quiet={quiet || undefined}
      data-running={running > 0 || undefined}
      data-waiting={waiting > 0 || undefined}
      // What the slot opens for (none, the dot, or the count's width in digits), so the composer's
      // top line can leave a gap the pill's width under it (subagents.css "The line stops at the hat").
      data-drawn={drawn || undefined}
      data-mark={
        target === undefined ? undefined : target.kind === "dot" ? "dot" : String(pullTabCountWidth(target.text))
      }
    >
      <button
        type="button"
        className="acpmux-tray-pull__tab"
        aria-label={label}
        title={label}
        onClick={(event) => {
          // Back folded to its one line; Option-click opens it at once.
          rememberTrayOpen(chat, event.altKey);
          setTrayTucked(false);
        }}
      >
        <span className="acpmux-tray-pull__hat" data-shown={target !== undefined || undefined}>
          <Icon name="disclosure.expanded" size={12} />
          <span
            ref={slot}
            className="acpmux-tray-pull__slot"
            aria-hidden="true"
            data-shown={target !== undefined || undefined}
            style={{ "--acpmux-tray-pull-mark": markWidth(mark) } as React.CSSProperties}
            onTransitionEnd={settle}
            onTransitionCancel={settle}
          >
            {mark?.kind === "dot" ? (
              <NeedsYouMark size={12} className="acpmux-tray-pull__dot" />
            ) : (
              mark?.kind === "count" && (
                <span className="acpmux-tray-pull__count" data-count={mark.text}>
                  <HatCount text={mark.text} value={mark.value} motion={capped ? "instant" : motion} />
                </span>
              )
            )}
          </span>
        </span>
      </button>
    </div>
  );
}
