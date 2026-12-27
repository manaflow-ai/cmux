// The motion of the anchored list's jumps (Jump up, the way back, the go-to-end keys): Jump to
// latest's ride in the shipped list (transcript/jumpWiring.ts `placeViewWith`), as the engine takes it.

import { prefersReducedMotion } from "../../../ui/mediaQuery";
import { MOTION_MS } from "../../../motion/scale.generated";
import { isAgentMotionOff } from "../../shared/motion";
import { cssTimeMs } from "../conversation/fold";
import { JUMP_CURVE, JUMP_GLIDE_VIEWPORTS, jumpDuration } from "../threadMinimap/model";
import type { ListGlide } from "./listEngine";

/// A jump's glide in `scroller`: the jump curve, the distance's duration scaled by the move token, at
/// most one viewport glided. Undefined, a cut, with cmux's animations off (ui.animations) or the
/// system's Reduce Motion.
export function jumpGlide(scroller: HTMLElement | null): ListGlide | undefined {
  if (!scroller) return undefined;
  if (isAgentMotionOff() || prefersReducedMotion()) return undefined;
  const style = scroller.ownerDocument.defaultView?.getComputedStyle(scroller);
  const move = cssTimeMs(style?.getPropertyValue("--agent-motion-move") ?? "");
  const scale = (move ?? MOTION_MS.standard) / MOTION_MS.standard;
  return { viewports: JUMP_GLIDE_VIEWPORTS, curve: JUMP_CURVE, ms: (distance) => jumpDuration(distance) * scale };
}
