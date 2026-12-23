// The page's own routes (hash routes next to `#/conversation/<id>[/message/<id>]`, which stays as it
// is): each opens one sheet the page draws over the daemon's operations. A host (the docked Home)
// only sets the hash; the "+" button and the palette set the same hash, so a plain browser works
// the same with no host.
//   #/new/message                  a new message or channel: people and Chiefs, an optional title
//   #/new/chief                    a new Chief (a page on the right side, not a sheet: ChiefPage)
//   #/conversation/<id>/invite     add people or Chiefs to a conversation
//   #/chief/<agent>/edit           edit a Chief's profile, backend, lock and history (a page too)
//   #/chief/<agent>/archive        archive (delete) a Chief, after a confirmation

export type HomeRoute =
  | { kind: "newMessage" }
  | { kind: "newChief" }
  | { kind: "invite"; conversation: string }
  | { kind: "editChief"; chief: string }
  | { kind: "archiveChief"; chief: string };

function isRouteId(text: string, start: number, end: number): boolean {
  if (end <= start) return false;
  for (let i = start; i < end; i += 1) {
    const c = text.charCodeAt(i);
    if (!((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95 || c === 45)) {
      return false;
    }
  }
  return true;
}

/** The sheet route a page URL's hash names, if any. */
export function parseRoute(hash: string): HomeRoute | undefined {
  if (hash.length < 11 || hash.charCodeAt(0) !== 35 || hash.charCodeAt(1) !== 47) return undefined;
  const end = hash.charCodeAt(hash.length - 1) === 47 ? hash.length - 1 : hash.length;
  const c2 = hash.charCodeAt(2);
  if (c2 === 110) {
    // "#/new/..."
    if (end === 13 && hash.startsWith("new/message", 2)) return { kind: "newMessage" };
    if (end === 11 && hash.startsWith("new/chief", 2)) return { kind: "newChief" };
    return undefined;
  }
  if (c2 === 99) {
    if (hash.startsWith("conversation/", 2)) {
      const idStart = 15;
      const suffixStart = end - 7;
      if (suffixStart > idStart && hash.startsWith("/invite", suffixStart) && isRouteId(hash, idStart, suffixStart)) {
        return { kind: "invite", conversation: hash.slice(idStart, suffixStart) };
      }
      return undefined;
    }
    if (hash.startsWith("chief/", 2)) {
      const idStart = 8;
      if (end - 5 > idStart && hash.startsWith("/edit", end - 5) && isRouteId(hash, idStart, end - 5)) {
        return { kind: "editChief", chief: hash.slice(idStart, end - 5) };
      }
      if (end - 8 > idStart && hash.startsWith("/archive", end - 8) && isRouteId(hash, idStart, end - 8)) {
        return { kind: "archiveChief", chief: hash.slice(idStart, end - 8) };
      }
    }
  }
  return undefined;
}

/** The hash of a route. */
export function routeHash(route: HomeRoute): string {
  switch (route.kind) {
    case "newMessage":
      return "#/new/message";
    case "newChief":
      return "#/new/chief";
    case "invite":
      return `#/conversation/${route.conversation}/invite`;
    case "editChief":
      return `#/chief/${route.chief}/edit`;
    case "archiveChief":
      return `#/chief/${route.chief}/archive`;
  }
}
