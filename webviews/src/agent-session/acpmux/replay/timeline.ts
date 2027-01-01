// Session replay's clock (ReplayScreen.tsx). Playback runs on replay time: the recorded wall clock
// with every quiet gap longer than IDLE_GAP_MS shortened to it, so a chat left open overnight
// still plays through in the time its work took.
import type { EventRecord } from "../eventRecord";

/// The longest pause replay keeps between two recorded events.
export const IDLE_GAP_MS = 2_000;

/** A tool call's start on the timeline: where jump to previous/next tool call lands. */
export type ReplayMark = { seq: number; time: number; label: string };

export type ReplayTimeline = {
  /** Each event's seq and replay time (ms after the first event), oldest first. */
  steps: { seq: number; time: number }[];
  /** Replay time of the last event. */
  duration: number;
  tools: ReplayMark[];
  /** Each finished turn's `turn_result`: where Continue from here can fork. */
  turnEnds: { seq: number; time: number }[];
};

/// Speeds the replay bar steps through, slowest first.
export const REPLAY_SPEEDS = [0.5, 1, 2, 4, 8, 16] as const;
const compareBySeq = (a: EventRecord, b: EventRecord) => a.seq - b.seq;

export function replayTimeline(events: readonly EventRecord[]): ReplayTimeline {
  const len = events.length;
  const steps: ReplayTimeline["steps"] = [];
  const tools: ReplayMark[] = [];
  const turnEnds: ReplayTimeline["turnEnds"] = [];
  if (len === 0) return { steps, duration: 0, tools, turnEnds };
  let sorted = true;
  for (let i = 1; i < len; i += 1) {
    if (events[i]!.seq < events[i - 1]!.seq) {
      sorted = false;
      break;
    }
  }
  const ordered = sorted ? events : events.slice().sort(compareBySeq);
  let time = 0;
  let previous: number | undefined;
  for (let i = 0; i < len; i += 1) {
    const event = ordered[i]!;
    const at = Number.isFinite(event.at) ? event.at : (previous ?? 0);
    if (previous !== undefined) {
      const delta = at - previous;
      if (delta > 0) time += delta < IDLE_GAP_MS ? delta : IDLE_GAP_MS;
    }
    previous = at;
    steps.push({ seq: event.seq, time });
    if (event.dir === "in") {
      const msg = event.msg;
      if (msg?.method === "session/update") {
        const update = msg.params?.update;
        if (update?.sessionUpdate === "tool_call")
          tools.push({ seq: event.seq, time, label: String(update.title ?? update.kind ?? "") });
      }
    } else if (event.dir === "mux" && event.kind === "turn_result") {
      turnEnds.push({ seq: event.seq, time });
    }
  }
  return { steps, duration: time, tools, turnEnds };
}

/** The last event at or before replay time `time`, which the transcript shows through (0: none). */
export function seqAt(timeline: ReplayTimeline, time: number): number {
  const { steps } = timeline;
  let low = 0;
  let high = steps.length;
  while (low < high) {
    const middle = (low + high) >> 1;
    if (steps[middle]!.time <= time) low = middle + 1;
    else high = middle;
  }
  return low === 0 ? 0 : steps[low - 1]!.seq;
}

/** `m:ss` for the replay clock. */
export function clockLabel(ms: number): string {
  const seconds = Math.floor(Math.max(ms, 0) / 1000);
  const rem = seconds % 60;
  const mins = (seconds - rem) / 60;
  return rem < 10 ? `${mins}:0${rem}` : `${mins}:${rem}`;
}

/// Within this much after a tool call's start, previous goes to the call before it (a media
/// player's previous track).
const RESTART_WINDOW_MS = 750;

/** The tool call to jump to from replay time `time`: the next one, or the previous one. */
export function toolMark(
  timeline: ReplayTimeline,
  time: number,
  direction: "next" | "previous",
): ReplayMark | undefined {
  const { tools } = timeline;
  const len = tools.length;
  if (len === 0 || Number.isNaN(time)) return undefined;
  if (direction === "next") {
    let low = 0;
    let high = len;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (tools[middle]!.time <= time) low = middle + 1;
      else high = middle;
    }
    return low < len ? tools[low] : undefined;
  }
  const cutoff = time - RESTART_WINDOW_MS;
  let low = 0;
  let high = len;
  while (low < high) {
    const middle = (low + high) >>> 1;
    if (tools[middle]!.time < cutoff) low = middle + 1;
    else high = middle;
  }
  return low > 0 ? tools[low - 1] : undefined;
}

/** The last turn finished by replay time `time`, which Continue from here forks through. */
export function continueSeq(timeline: ReplayTimeline, time: number): number | undefined {
  const { turnEnds } = timeline;
  const len = turnEnds.length;
  if (len === 0 || Number.isNaN(time)) return undefined;
  let low = 0;
  let high = len;
  while (low < high) {
    const middle = (low + high) >>> 1;
    if (turnEnds[middle]!.time <= time) low = middle + 1;
    else high = middle;
  }
  return low > 0 ? turnEnds[low - 1]!.seq : undefined;
}
