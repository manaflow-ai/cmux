// A mouse click on a page's row as the host's link rule reads it (cmux-browser-rules `Gesture::of`,
// `BookmarkOpenDisposition.from`): the host decides what it opens, with the person's `browser.links.*`.
// Leo, 2026-12-11: "let's get middle clicking opening new tabs working in our built in browser. and i
// guess command click or whatever as well."

/** A click's facts for the host: `button` 2 is the middle button (the DOM's 1), as AppKit numbers it. */
export interface LinkClick {
  button: number;
  command: boolean;
  shift: boolean;
  option: boolean;
}

interface ClickFacts {
  button: number;
  metaKey: boolean;
  shiftKey: boolean;
  altKey: boolean;
}

export function linkClick(event: ClickFacts): LinkClick {
  return { button: event.button === 1 ? 2 : 0, command: event.metaKey, shift: event.shiftKey, option: event.altKey };
}

/** A middle click, or a Command click: Chrome opens the link in a new tab. */
export function opensNewTab(event: ClickFacts): boolean {
  return event.button === 1 || (event.button === 0 && event.metaKey);
}
