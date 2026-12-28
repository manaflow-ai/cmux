/// End or Cmd-Down without Shift (Shift-End extends a row range): the go-to-end keys of a focused
/// transcript row, in both lists (VirtualTranscript.tsx `rowKeyDown`, list/useListKeys.ts).
type LatestKeyEvent = Pick<KeyboardEvent, "key" | "metaKey" | "shiftKey"> & {
  ctrlKey?: boolean;
  altKey?: boolean;
  defaultPrevented?: boolean;
  isComposing?: boolean;
  keyCode?: number;
  nativeEvent?: { isComposing?: boolean; keyCode?: number };
};

export function toLatestKey(event: LatestKeyEvent): boolean {
  if (
    event.defaultPrevented ||
    event.isComposing ||
    event.keyCode === 229 ||
    event.nativeEvent?.isComposing ||
    event.nativeEvent?.keyCode === 229
  )
    return false;
  if (event.shiftKey || event.ctrlKey || event.altKey) return false;
  return (event.key === "End" && !event.metaKey) || (event.metaKey && event.key === "ArrowDown");
}
