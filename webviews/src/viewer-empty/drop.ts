// Paths from a drop onto an empty state. A page sees a dropped item's path only when the drag
// carries it as text: `text/uri-list` file URLs (cmux's own file rows, most editors) or an
// absolute path in `text/plain`. WebKit hides the path of a Finder file (only its name), so the
// native host accepts those drags itself and opens them (diff-host.md "Empty state").

export interface DroppedItem {
  /** The absolute path, when the drag exposed one. */
  path: string | null;
  /** The display name (the file name even when the path is hidden). */
  name: string;
}

type TransferLike = {
  types?: readonly string[] | DOMStringList;
  getData(type: string): string;
  files?: ArrayLike<{ name: string; path?: unknown }> | null;
};

const FILE_SCHEME_RE = /^file:\/\//i;
const TRAILING_SLASH_RE = /\/+$/;

/** Whether a drag may carry something to open (files or text), for the drop highlight. */
export function dragMayOpen(transfer: { types?: readonly string[] | DOMStringList } | null): boolean {
  const types = transfer?.types;
  if (!types) return false;
  for (let i = 0; i < types.length; i += 1) {
    const type = types[i];
    if (type === "Files" || type === "text/uri-list" || type === "text/plain") return true;
  }
  return false;
}

/** The first dropped item, or null when the drop has nothing usable. */
export function droppedItem(transfer: TransferLike | null): DroppedItem | null {
  if (!transfer) return null;
  const uriList = safeData(transfer, "text/uri-list");
  if (uriList) {
    let start = 0;
    const len = uriList.length;
    while (start <= len) {
      const nl = uriList.indexOf("\n", start);
      const lineEnd = nl < 0 ? len : nl > start && uriList.charCodeAt(nl - 1) === 13 ? nl - 1 : nl;
      const value = uriList.slice(start, lineEnd).trim();
      if (value && !value.startsWith("#")) {
        const path = fileURLPath(value);
        if (path) return { path, name: baseOf(path) };
      }
      if (nl < 0) break;
      start = nl + 1;
    }
  }
  const text = safeData(transfer, "text/plain").trim();
  if (text.startsWith("/") && !text.includes("\n")) return { path: text, name: baseOf(text) };
  const fromURL = fileURLPath(text);
  if (fromURL) return { path: fromURL, name: baseOf(fromURL) };
  const file = transfer.files?.[0];
  if (file) {
    // Electron and some Chromium hosts expose the path on the File.
    const path = typeof file.path === "string" && file.path.startsWith("/") ? file.path : null;
    return { path, name: file.name };
  }
  return null;
}

function safeData(transfer: TransferLike, type: string): string {
  try {
    return transfer.getData(type) ?? "";
  } catch {
    return "";
  }
}

function fastFileURLPath(value: string): string | null | undefined {
  let pathStart = 7;
  if (value.charCodeAt(pathStart) !== 47) {
    if (value.length > 16 && value.charCodeAt(16) === 47 && value.slice(7, 16).toLowerCase() === "localhost") {
      pathStart = 16;
    } else {
      return undefined;
    }
  }
  if (pathStart + 1 < value.length && value.charCodeAt(pathStart + 1) === 47) return undefined;
  for (let i = pathStart; i < value.length; i += 1) {
    const code = value.charCodeAt(i);
    if (
      code < 0x21 ||
      code >= 0x7f ||
      code === 0x25 || // percent
      code === 0x5c || // backslash
      code === 0x3f || // query
      code === 0x23 || // hash
      code === 0x27 || // apostrophe
      code === 0x7c || // pipe (Windows drive letter)
      (code === 0x2f && i + 1 < value.length && value.charCodeAt(i + 1) === 0x2e) // dot segment
    ) {
      return undefined;
    }
  }
  let end = value.length;
  while (end > pathStart + 1 && value.charCodeAt(end - 1) === 47) end -= 1;
  return value.slice(pathStart, end);
}

function fileURLPath(value: string): string | null {
  if (!FILE_SCHEME_RE.test(value)) return null;
  const fast = fastFileURLPath(value);
  if (fast !== undefined) return fast;
  try {
    const url = new URL(value);
    if (url.host && url.host !== "localhost") return null;
    const path = decodeURIComponent(url.pathname);
    return path.length > 1 ? path.replace(TRAILING_SLASH_RE, "") : path;
  } catch {
    return null;
  }
}

function baseOf(path: string): string {
  let end = path.length - 1;
  while (end >= 0 && path.charCodeAt(end) === 47) end -= 1;
  if (end < 0) return path;
  const slash = path.lastIndexOf("/", end);
  return slash < 0 ? path.slice(0, end + 1) : path.slice(slash + 1, end + 1);
}
