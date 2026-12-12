/// End or Cmd-Down without Shift (Shift-End extends a row range): the go-to-end keys of a focused
/// transcript row, in both lists (VirtualTranscript.tsx `rowKeyDown`, list/useListKeys.ts).
export function toLatestKey(event: Pick<KeyboardEvent, "key" | "metaKey" | "shiftKey">): boolean {
  return !event.shiftKey && (event.key === "End" || (event.metaKey && event.key === "ArrowDown"));
}
