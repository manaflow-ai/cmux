import { type Translate } from "../../../chat/transcript/i18n";
import { numberedImageLabels } from "../../../chat/transcript/imageLabel";
import { NativeError } from "../../../chat/transcript/nativeError";
import type { SummarySource } from "../../../chat/transcript/summary/sessionSummary";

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
  const images = sources.filter((source) => source.kind === "image");
  const named = numberedImageLabels(
    t,
    images.map((source) => ({ name: source.label, source: source.image?.source })),
  );
  const labels = new Map(images.map((source, index) => [source, named[index]!]));
  return sources.map((source) => labels.get(source) ?? source.label);
}

/// The file a file source names: an absolute path as written, or a relative one under the chat's
/// folder, with `.` and `..` resolved. Any folder: the App decides what opens (`openSourceFile`).
/// None for a home-relative path, one with a NUL, or a relative one with no folder to resolve it in.
export function sourcePath(path: string, cwd?: string): string | undefined {
  if (!path || path.startsWith("~") || path.includes("\0")) return;
  if (!path.startsWith("/") && !cwd?.startsWith("/")) return;
  const parts: string[] = [];
  for (const part of (path.startsWith("/") ? path : `${cwd}/${path}`).split("/"))
    if (part === "..") parts.pop();
    else if (part && part !== ".") parts.push(part);
  return `/${parts.join("/")}`;
}
