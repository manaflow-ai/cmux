// The transcript's one scroll writer (cmuxterm-hq docs/design/agent-transcript-clean-slate.md,
// invariant 1). Every write to the chat scroller's offset (follow, find, jump, fold, older pages,
// the minimaps, keys) goes through here, and the `cmux-perf/transcript-scroll-writer` lint refuses
// `scrollTop =`, `scrollTo`, `scrollBy` and `scrollIntoView` anywhere else in the transcript's files.
//
// Today a write lands at once, exactly as the callers' own writes did, so the list behaves the same;
// what one owner adds is a name on every write and the one place the anchored list (step 4) turns
// into "read the anchor, change the DOM, measure, restore the anchor".
//
// With `globalThis.__cmuxScrollTrace` set to an array (the replay bench sets it), each write that
// moves the offset pushes `{ writer, from, to, at }`, capped at TRACE_CAP entries.

export type ScrollWriter =
  | "follow"
  | "open"
  | "jump"
  | "glide"
  | "find"
  | "reveal"
  | "older"
  | "lift"
  | "fold"
  | "momentum"
  | "wheel"
  | "keys"
  | "minimap"
  | "anchor"
  | "steps";

type Node = Pick<HTMLElement, "scrollTop">;
type Trace = { writer: ScrollWriter; from: number; to: number; at: number }[];

const TRACE_CAP = 20_000;

const traceLog = () => (globalThis as { __cmuxScrollTrace?: Trace }).__cmuxScrollTrace;

/// Writes through here per scroller: an offset read before the last write is still the offset while
/// this count holds (`scrollWrites`).
const writes = new WeakMap<object, number>();

/** How many writes this scroller's offset has taken. An offset read and the count taken with it stay the
 * scroller's offset until the count moves or a frame scrolls it (the reader's own scroll lands at the
 * frame's start, before its scroll event). */
export function scrollWrites(node: object): number {
  return writes.get(node) ?? 0;
}

/** Writes the scroller's offset. It reads nothing back unless tracing, so it forces no layout. */
export function writeScrollTop(node: Node, top: number, writer: ScrollWriter): void {
  writes.set(node, (writes.get(node) ?? 0) + 1);
  const log = traceLog();
  if (!Array.isArray(log) || log.length >= TRACE_CAP) {
    node.scrollTop = top;
    return;
  }
  const from = node.scrollTop;
  node.scrollTop = top;
  const to = node.scrollTop;
  if (Math.abs(to - from) >= 0.01) log.push({ writer, from, to, at: performance.now() });
}

/** Whether a follow write to `end` would only cut the browser's spring back short. On macOS a trackpad
 * scroll that reaches a scroller's end stretches it (elastic overscroll), and WebKit reports the stretch
 * in `scrollTop`, past `scrollHeight - clientHeight`. The browser springs it back to that end on its own
 * curve. A write that lands at the same end cancels the spring, and the offset snaps up the whole stretch
 * in one frame. Leo, 2026-11-29 (ask-f2414f5c8e): "i scroll to the bottom it jolts me up a bit to make
 * sure i am within some pixel amount from the bottom ... just not jolt and force me up as a correction in
 * the frist place". A write to an end past the stretch (the content grew) still lands. */
export function springingBackTo(
  node: Pick<HTMLElement, "scrollTop" | "scrollHeight" | "clientHeight">,
  end: number,
): boolean {
  const physicalEnd = Math.max(0, node.scrollHeight - node.clientHeight);
  return node.scrollTop > physicalEnd + 0.5 && end >= physicalEnd - 0.5;
}

/** Moves the scroller's offset by `delta` px. */
export function writeScrollBy(node: Node, delta: number, writer: ScrollWriter): void {
  writeScrollTop(node, node.scrollTop + delta, writer);
}
