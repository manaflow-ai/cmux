import { createContext, useContext, type ReactNode } from "react";
import { Clock } from "../../../ui/Typography";
import { formatDuration } from "../../../chat/transcript/conversation/turns";
import { useNow } from "../../../chat/transcript/subagents/subagentGroupModel";

// One page clock subscription for this entire Summary, however many tasks it lists.
// Only elapsed labels consume its value: finished rows are never revisited on a tick.
const TaskNow = createContext(0);

export function SummaryTaskClock({ live, children }: { live: boolean; children: ReactNode }) {
  const now = useNow(live);
  return <TaskNow.Provider value={now}>{children}</TaskNow.Provider>;
}

export function RunningElapsed({ startedAt }: { startedAt: number }) {
  const now = useContext(TaskNow);
  return <Clock text={formatDuration(Math.max(0, now - startedAt))} />;
}
