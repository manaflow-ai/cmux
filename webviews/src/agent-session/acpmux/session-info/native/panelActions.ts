// Native chrome sends intents; the page keeps the same width, folds and section order as the web panel.
import { DEFAULT_ORDER, moveTo, setSectionOrder } from "../sectionOrder";
import {
  SESSION_INFO_WIDTH,
  setSessionInfoOpen,
  setSessionInfoSection,
  setSessionInfoWidth,
  type SessionInfoSectionId,
} from "../sessionInfoState";
import type { NativeInfoSection } from "./model";

const KNOWN_SECTIONS: ReadonlySet<string> = new Set(DEFAULT_ORDER);
const WIDTH_ACTION_RE = /^width:(\d{1,4})$/;
const FOLD_ACTION_RE = /^fold:([a-z]+):([01])$/;
const MOVE_ACTION_RE = /^move:([a-z]+):([a-z]+)$/;

const known = (id: string): id is SessionInfoSectionId => KNOWN_SECTIONS.has(id);

export function panelAction(id: string, sections: readonly NativeInfoSection[] = []): boolean {
  if (id === "close") {
    setSessionInfoOpen(false);
    return true;
  }
  if (id === "width:reset") {
    setSessionInfoWidth(SESSION_INFO_WIDTH.fallback);
    return true;
  }
  const width = WIDTH_ACTION_RE.exec(id);
  if (width) {
    setSessionInfoWidth(Math.min(SESSION_INFO_WIDTH.max, Math.max(SESSION_INFO_WIDTH.min, Number(width[1]))));
    return true;
  }
  const fold = FOLD_ACTION_RE.exec(id);
  if (fold && known(fold[1]!)) {
    setSessionInfoSection(fold[1], fold[2] === "1");
    return true;
  }
  const move = MOVE_ACTION_RE.exec(id);
  if (!move || !known(move[1]!)) return false;
  const from = move[1] as SessionInfoSectionId;
  const before = move[2]!;
  const shown: SessionInfoSectionId[] = [];
  let hasFrom = false;
  let beforeInRest = -1;
  let restCount = 0;
  for (let i = 0; i < sections.length; i += 1) {
    const section = sections[i]!;
    if (!section.reorderable) continue;
    const sectionId = section.id;
    shown.push(sectionId);
    if (sectionId === from) {
      hasFrom = true;
    } else {
      if (before !== "end" && beforeInRest < 0 && sectionId === before) beforeInRest = restCount;
      restCount += 1;
    }
  }
  if (!hasFrom || (before !== "end" && before !== from && beforeInRest < 0)) return false;
  if (from === before) return true;
  // As a drag: the pinned head never moves, and nothing lands above it (sectionOrder.ts moveTo).
  setSectionOrder(moveTo(shown, from, before === "end" ? restCount : beforeInRest));
  return true;
}
