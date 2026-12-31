// cmux's own app icon for the "Open in" menu's first row (`browser.list`'s `cmuxIcon`, the running
// build's icon; Leo 2026-12-16: "cmux browser" should just have the app icon). Kept for the page's
// life, so every open after the first draws it at once; `null` once a host answered without one (a
// globe then). Its own module: OpenInMenu.tsx exports only components (fast refresh).
let cmuxIcon: string | null | undefined;

export function keptCmuxIcon(): string | null | undefined {
  return cmuxIcon;
}

/** Takes a `browser.list` answer's icon: only a data: image is ever drawn. */
export function takeCmuxIcon(icon: unknown): string | null {
  cmuxIcon = typeof icon === "string" && icon.startsWith("data:image/") ? icon : (cmuxIcon ?? null);
  return cmuxIcon;
}

/** Tests start from nothing. */
export function resetOpenInMenuIcon(): void {
  cmuxIcon = undefined;
}
