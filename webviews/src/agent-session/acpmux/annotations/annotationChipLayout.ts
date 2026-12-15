import type { CSSProperties } from "react";
import type { Translate } from "../i18n";
import { annotationNumberRuns, type ResponseAnnotation } from "./annotationModel";

export const POPOVER_WIDTH = 384;
const SIDE_OFFSET = 6;
const EDGE = 8;

/** Under this much room on its own side, the card opens on the other side when that has more. */
const MIN_ROOM = 160;

/** Where the hover card goes: on its own side of the anchor (over the composer's chip, under a
 * reply's marker), or the other side when its own has too little room and the other has more,
 * so a sent message's chip near the window's top opens its card below, not off the top. Pinned
 * by the edge that faces the anchor, so its own height never moves it onto the anchor. */
export function annotationListPlacement(
  box: { left: number; top: number; bottom: number },
  innerWidth: number,
  innerHeight: number,
  below: boolean,
): CSSProperties {
  const width = Math.min(POPOVER_WIDTH, innerWidth - 2 * EDGE);
  const left = Math.max(EDGE, Math.min(box.left, innerWidth - EDGE - width));
  const roomAbove = box.top - SIDE_OFFSET - EDGE;
  const roomBelow = innerHeight - box.bottom - SIDE_OFFSET - EDGE;
  const own = below ? roomBelow : roomAbove;
  const other = below ? roomAbove : roomBelow;
  const under = own < MIN_ROOM && other > own ? !below : below;
  const room = under ? roomBelow : roomAbove;
  const maxHeight = Math.min(320, Math.max(room, 0), innerHeight - 16);
  return under
    ? { left, top: box.bottom + SIDE_OFFSET, width, maxHeight }
    : { left, bottom: innerHeight - box.top + SIDE_OFFSET, width, maxHeight };
}

/** The chip's words: "Annotation 3" for one, "Annotations 2–4" or "Annotations 2, 5" for several. */
export function annotationChipLabel(t: Translate, annotations: readonly ResponseAnnotation[]): string {
  const numbers = annotations.map((annotation, index) => annotation.number ?? index + 1);
  return numbers.length === 1
    ? t("annotation.label", { number: numbers[0] })
    : t("annotation.labels", { numbers: annotationNumberRuns(numbers) });
}
