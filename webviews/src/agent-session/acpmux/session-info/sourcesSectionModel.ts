import { type Translate } from "../i18n";
import { isPlaceholderImageName } from "../imageLabel";
import { NativeError } from "../nativeError";
import type { SummarySource } from "../summary/sessionSummary";

export const SOURCES_SHOWN = 4;
/// Opens a file source. `file.open` takes only a file under the chat's folders; its tab refusal
/// preserves the gesture, so the validated editor route can retry. A file outside the chat's folders
/// (a scratch image in /tmp the chat read) opens the way a path chip in the chat opens it
/// (`link.openPath`: cmux's file pages, under Settings `agentPane.links.outsideRoots`), which the
/// refusal also leaves the gesture for (cmux#66270: those rows were plain text and opened nothing).
export async function openSourceFile(
  path: string,
  native: (method: string, params: Record<string, unknown>) => Promise<unknown>,
) {
  try {
    return await native("file.open", { path, where: "tab" });
  } catch (error) {
    if (!(error instanceof NativeError)) throw error;
    if (error.code === "transport.path_invalid") return native("file.open", { path, where: "editor" });
    if (error.code === "transport.path_outside_roots") return native("link.openPath", { path });
    throw error;
  }
}

/// Each source's row name, in order: a pasted image with no name of its own (WebKit's "image.png")
/// is "Screenshot 1", "Screenshot 2", ... in chat order, numbered across the whole list so a row
/// keeps its number when View all unfolds; every other source is its label.
export function sourceLabels(t: Translate, sources: readonly SummarySource[]): string[] {
  const len = sources.length;
  const out: string[] = [];
  let number = 0;
  for (let i = 0; i < len; i += 1) {
    const source = sources[i]!;
    if (source.kind !== "image") {
      out.push(source.label);
      continue;
    }
    const name = source.label;
    if (!isPlaceholderImageName(name)) {
      out.push(name.trim());
      continue;
    }
    number += 1;
    const from = source.image?.source?.trim();
    out.push(
      from ? t("image.screenshotFromNumbered", { source: from, number }) : t("image.screenshotNumbered", { number }),
    );
  }
  return out;
}

function isCleanAbsolutePath(path: string): boolean {
  const len = path.length;
  if (len === 1) return true;
  if (path.charCodeAt(len - 1) === 47) return false;
  let segStart = 1;
  for (let i = 1; i <= len; i += 1) {
    if (i === len || path.charCodeAt(i) === 47) {
      const segLen = i - segStart;
      if (segLen === 0) return false;
      if (segLen === 1 && path.charCodeAt(segStart) === 46) return false;
      if (segLen === 2 && path.charCodeAt(segStart) === 46 && path.charCodeAt(segStart + 1) === 46) return false;
      segStart = i + 1;
    }
  }
  return true;
}

function isCleanRelativePath(path: string): boolean {
  const len = path.length;
  if (len === 0 || path.charCodeAt(0) === 47 || path.charCodeAt(len - 1) === 47) return false;
  let segStart = 0;
  for (let i = 0; i <= len; i += 1) {
    if (i === len || path.charCodeAt(i) === 47) {
      const segLen = i - segStart;
      if (segLen === 0) return false;
      if (segLen === 1 && path.charCodeAt(segStart) === 46) return false;
      if (segLen === 2 && path.charCodeAt(segStart) === 46 && path.charCodeAt(segStart + 1) === 46) return false;
      segStart = i + 1;
    }
  }
  return true;
}

function appendNormalizedSegments(parts: string[], raw: string): void {
  const len = raw.length;
  let segStart = 0;
  for (let i = 0; i <= len; i += 1) {
    if (i === len || raw.charCodeAt(i) === 47) {
      const segLen = i - segStart;
      if (segLen > 0) {
        if (segLen === 1 && raw.charCodeAt(segStart) === 46) {
          // skip "."
        } else if (segLen === 2 && raw.charCodeAt(segStart) === 46 && raw.charCodeAt(segStart + 1) === 46) {
          parts.pop();
        } else {
          parts.push(raw.slice(segStart, i));
        }
      }
      segStart = i + 1;
    }
  }
}

/// The file a file source names: an absolute path as written, or a relative one under the chat's
/// folder, with `.` and `..` resolved. Any folder: the App decides what opens (`openSourceFile`).
/// None for a home-relative path, one with a NUL, or a relative one with no folder to resolve it in.
export function sourcePath(path: string, cwd?: string): string | undefined {
  if (!path || path.charCodeAt(0) === 126 || path.includes("\0")) return;
  const isAbs = path.charCodeAt(0) === 47;
  if (!isAbs && (!cwd || cwd.charCodeAt(0) !== 47)) return;
  if (isAbs) {
    if (isCleanAbsolutePath(path)) return path;
    const parts: string[] = [];
    appendNormalizedSegments(parts, path);
    return `/${parts.join("/")}`;
  }
  if (isCleanAbsolutePath(cwd!) && isCleanRelativePath(path)) {
    return cwd!.length === 1 ? `/${path}` : `${cwd}/${path}`;
  }
  const parts: string[] = [];
  appendNormalizedSegments(parts, cwd!);
  appendNormalizedSegments(parts, path);
  return `/${parts.join("/")}`;
}
