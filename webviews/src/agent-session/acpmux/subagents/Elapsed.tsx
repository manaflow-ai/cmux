// A running time as its own leaf: the only part of the composer's hat (SubagentTray.tsx) that the
// clock's second draws. The hat, its header and its lines used to read the clock themselves, so every
// second drew all of them again, with every Tick, mark and menu in them, while the person scrolled a
// running turn (Leo, 2026-11-09: "im still sometimes seeing a flicker on the composer/composer hat when
// scrolling and things are running in background aka time is ticking"). Now they draw on an event (a
// line joins, ends or changes its words) and the second changes one text node, in place: no element is
// added or removed, and the time's tabular figures (`acpmux-summary-meta`) keep its width from moving
// what sits beside it.
import { createContext, use, useState, type ReactNode } from "react";
import { Clock } from "../../../ui/Typography";
import { formatDuration } from "../conversation/turns";
import { useNow } from "./subagentGroupModel";

/// Inside it, an `Elapsed` draws each unit as its own span ("3h", " 57m", " 30s"), numbered by place
/// (`data-elapsed-place`, 0 for the leading unit), so a narrow row drops whole units from the end with CSS
/// ("3h 57m", then "3h"), never cutting a figure (the composer hat's crown, crownFit.ts). Each span is keyed
/// by its unit, so a tick still changes one text node in place.
export const ElapsedUnits = createContext(false);

function DurationUnits({ text }: { text: string }): ReactNode {
  return text.split(" ").map((part, place) => (
    <span key={part.replace(/[\d.]+/g, "")} data-elapsed-place={place}>
      {place === 0 ? part : ` ${part}`}
    </span>
  ));
}

/// How long something has run, as formatDuration writes it: from `since` to `until`, or to now while
/// `until` is unset, then ticking each second on the page clock (subagentGroupModel.ts `useNow`, which
/// counts on the session's clock and rests while the page is hidden). An ended time reads no clock.
/// `ended`: it ended with no end time known (a finished subagent whose report has no `endedAt`): its
/// time stops where it was when it ended, never counting on.
/// `clock`: the time is its own element, a `Clock` with this class, as wide as the widest text of its
/// shape (ui/Typography.tsx), so a tick never moves what sits after it (the hat's summary time).
export function Elapsed({
  since,
  until,
  ended = false,
  clock,
}: {
  since: number;
  until?: number;
  ended?: boolean;
  clock?: string;
}): ReactNode {
  const units = use(ElapsedUnits);
  const now = useNow(until === undefined && !ended);
  const [stoppedAt, setStoppedAt] = useState<number | undefined>(ended ? now : undefined);
  if (ended && stoppedAt === undefined) setStoppedAt(now);
  else if (!ended && stoppedAt !== undefined) setStoppedAt(undefined);
  const text = formatDuration(Math.max(0, (until ?? (ended ? (stoppedAt ?? now) : now)) - since));
  if (clock !== undefined) return <Clock className={clock} text={text} />;
  return units ? <DurationUnits text={text} /> : text;
}
