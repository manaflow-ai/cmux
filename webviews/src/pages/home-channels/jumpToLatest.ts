// The home timeline's Jump to latest request. A plain module (not Timeline.tsx) so the component
// file exports only components and keeps React Refresh: the page's End / Cmd+Down binding calls
// requestHomeJumpToLatest, and Timeline listens for HOME_JUMP_TO_LATEST.
export const HOME_JUMP_TO_LATEST = "cmux-home-jump-to-latest";

export function requestHomeJumpToLatest(): void {
  window.dispatchEvent(new Event(HOME_JUMP_TO_LATEST));
}
