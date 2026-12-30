// A running time as its own leaf: the only part of the composer's hat (SubagentTray.tsx) that the
// clock's second draws. The hat, its header and its lines used to read the clock themselves, so every
// second drew all of them again, with every Tick, mark and menu in them, while the person scrolled a
// running turn (Leo, 2026-11-09: "im still sometimes seeing a flicker on the composer/composer hat when
// scrolling and things are running in background aka time is ticking"). Now they draw on an event (a
// line joins, ends or changes its words) and the second changes one text node, in place: no element is
// added or removed, and the time's tabular figures (`acpmux-summary-meta`) keep its width from moving
// what sits beside it.
import { use, useLayoutEffect, useState, type ReactNode } from "react";
import { Clock } from "../../../ui/Typography";
import { formatDuration } from "../conversation/turns";
import { ElapsedUnits } from "./elapsedUnits";
import { useNow } from "./subagentGroupModel";

const ELAPSED_DIGIT_RE = /[\d.]+/g;

/// A duration's units, each its own span (elapsedUnits.ts).
function DurationUnits({ text }: { text: string }): ReactNode {
  return text.split(" ").map((part, place) => (
    <span key={part.replace(ELAPSED_DIGIT_RE, "")} data-elapsed-place={place}>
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
class StoppedAtHolder {
  value: number | undefined;

  constructor(initial: number | undefined) {
    this.value = initial;
  }

  commit(next: number | undefined): void {
    this.value = next;
  }
}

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
  const [stoppedHolder] = useState(() => new StoppedAtHolder(ended ? now : undefined));
  const stoppedAt = ended ? (stoppedHolder.value ?? now) : undefined;
  useLayoutEffect(() => {
    stoppedHolder.commit(stoppedAt);
  }, [stoppedHolder, stoppedAt]);
  const text = formatDuration(Math.max(0, (until ?? (ended ? (stoppedAt ?? now) : now)) - since));
  if (clock !== undefined) return <Clock className={clock} text={text} />;
  return units ? <DurationUnits text={text} /> : text;
}
