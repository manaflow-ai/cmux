// The images a tool call produced, for the strip under its row (ToolRow): the images it returned
// (ACP `image` blocks, kept as data URLs, and those of an MCP envelope its text then leaves out,
// toolResult.ts) and the image files it wrote or printed (a screenshot
// it saved, a chart it rendered): the file it edited, its locations, and absolute image paths in
// its output. Files load through the host like a reply's local image (ReplyImage), so only files
// inside the session's folders show; a PDF shows its first page (the host draws it), and a video
// or audio file plays inline (ReplyMedia). A running call can show envelope images before it finishes.
import type { AcpmuxActivity } from "./model";
import { editedPaths } from "./toolPaths";
import { envelopeImages, MAX_TOOL_IMAGES } from "./conversation/toolResult";
import { MEDIA_EXTENSIONS } from "./chips/mediaKind";
import { isTemplatePath } from "./chips/paths";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

/// The most images a call's envelope gives its strip, and the most of its own besides.
export { MAX_TOOL_IMAGES };
const mediaExtensions = MEDIA_EXTENSIONS.join("|");
const IMAGE_FILE = new RegExp(`\\.(png|jpe?g|gif|webp|svg|heic|tiff?|bmp|pdf|${mediaExtensions})$`, "i");
/// Fast check without lookbehind or path backtracking: an output with no matching extension cannot
/// match `IMAGE_PATH`.
const IMAGE_EXT_HINT = new RegExp(`\\.(?:png|jpe?g|gif|webp|svg|heic|pdf|${mediaExtensions})(?![\\w-])`, "i");
/// An absolute image or media path in output text, ended by space, a quote or a bracket.
const IMAGE_PATH = new RegExp(
  "(?<![\\w./:~-])/[^\\s\"'`()<>[\\]]+\\.(?:png|jpe?g|gif|webp|svg|heic|pdf|" + mediaExtensions + ")(?![\\w-])",
  "gi",
);
const TRAILING_PUNCT_RE = /[.,;:]+$/;

/// Whether the call's strip shows the images its result's envelope holds, which its text then
/// leaves out (toolResult.ts): running and finished calls, never a shell's, whose output shows as
/// it came.
export function stripsEnvelopeImages(tool: Tool): boolean {
  const shell = tool.kind === "execute" && Boolean(tool.command);
  return !shell;
}

/// The call's images, each once: its envelope's (at most `MAX_TOOL_IMAGES`), then the ones it
/// returned and the files it wrote, at most `MAX_TOOL_IMAGES` of those, as without an envelope.
function addImage(found: string[], source: string): void {
  if (found.length < MAX_TOOL_IMAGES && !found.includes(source)) found.push(source);
}

function addImageFile(found: string[], path: string): void {
  // A template in code or a command line (`/src/${variant}-320.png`) names no file.
  if (path.charCodeAt(0) === 47 /* / */ && IMAGE_FILE.test(path) && !isTemplatePath(path)) addImage(found, path);
}

export function toolImages(tool: Tool): string[] {
  const envelope = stripsEnvelopeImages(tool) ? envelopeImages(tool.output) : undefined;
  // A running call has no completed ACP image list or file paths yet, but its result envelope can
  // already contain a screenshot. Keep that early image visible without treating later files as
  // finished output.
  if (tool.status === "pending" || tool.status === "in_progress") return envelope ?? [];
  const found: string[] = [];
  const images = tool.images;
  if (images) {
    for (let i = 0; i < images.length && found.length < MAX_TOOL_IMAGES; i += 1) addImage(found, images[i]!);
  }
  // A read that returned its image (Claude Code's Read of a PNG) already shows that file: its path
  // would draw it again, as "Image unavailable" when the chat runs on another machine.
  const readItsImage = tool.kind === "read" && Boolean(images?.length);
  if (!readItsImage && found.length < MAX_TOOL_IMAGES) {
    const edited = editedPaths(tool);
    for (let i = 0; i < edited.length && found.length < MAX_TOOL_IMAGES; i += 1) addImageFile(found, edited[i]!);
    const locations = tool.locations;
    if (locations) {
      for (let i = 0; i < locations.length && found.length < MAX_TOOL_IMAGES; i += 1)
        addImageFile(found, locations[i]!.path);
    }
  }
  const output = tool.output;
  if (found.length < MAX_TOOL_IMAGES && output && output.includes("/") && IMAGE_EXT_HINT.test(output)) {
    IMAGE_PATH.lastIndex = 0;
    try {
      let match: RegExpExecArray | null;
      while (found.length < MAX_TOOL_IMAGES && (match = IMAGE_PATH.exec(output)) !== null) {
        const raw = match[0];
        const last = raw.charCodeAt(raw.length - 1);
        addImageFile(
          found,
          last === 46 || last === 44 || last === 59 || last === 58 ? raw.replace(TRAILING_PUNCT_RE, "") : raw,
        );
      }
    } finally {
      IMAGE_PATH.lastIndex = 0;
    }
  }
  if (!envelope || envelope.length === 0) return found;
  if (found.length === 0) return envelope;
  const merged = envelope.slice();
  for (let i = 0; i < found.length; i += 1) {
    const source = found[i]!;
    if (!envelope.includes(source)) merged.push(source);
  }
  return merged;
}
