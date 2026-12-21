// Which reply text names a local path, for its chip (decision D4). The page only decides how a
// path looks; the host checks every open again (file.open: the pane's roots and a user gesture).
// A path on the deny list draws as plain text here, and the host refuses it as well.

/// A local path a link points at: absolute (`/Users/…/README.md`), from home (`~/…`), a `file://`
/// URL, or relative (`./notes.md`, `docs/a.md`), which the host resolves from the session's folder.
const FILE_URL_RE = /^file:\/\//i;
const SCHEME_RE = /^[A-Za-z][A-Za-z0-9+.-]*:/;
const COMPILER_CODE_PATH_RE = /^\.?[\w@+-]+\/(?:[\w.@+-]+\/)*[\w@+-][\w.@+-]*\.[A-Za-z0-9]{1,12}:\d+(?::\d+)?$/;
const ABSOLUTE_CODE_PATH_RE = /^(?:~|\.{1,2})?\/[^\t\n`'"<>|*?$;&(){}[\]]+$/;
const RELATIVE_CODE_PATH_RE = /^\.?[\w@+-]+\/(?:[\w.@+-]+\/)*[\w@+-][\w.@+-]*\.[A-Za-z0-9]{1,12}$/;
const FILE_EXT_RE = /\.[A-Za-z0-9]{1,12}$/;
const TRAILING_LINK_PUNCT_RE = /[.,;:!?*_]+$/;
const HTTP_HOST_RE = /^https?:\/\/[^/?#]*[A-Za-z0-9]/;
const LINE_SUFFIX_RE = /:(\d+)(?::\d+)?$/;
const STRIP_LINE_RE = /:\d+(?::\d+)?$/;
const TEMPLATE_PATH_RE = /\$\{|\{\{|[<>*]/;

export function linkPath(href: string): string | undefined {
  if (isTemplatePath(safeDecode(href))) return undefined;
  if (href.length >= 7 && FILE_URL_RE.test(href)) {
    try {
      const url = new URL(href);
      if (url.host && url.host !== "localhost") return undefined;
      return stripLine(decodeURIComponent(url.pathname));
    } catch {
      return undefined;
    }
  }
  const c0 = href.charCodeAt(0);
  if (href.startsWith("//") || c0 === 35 || c0 === 63 || (href.includes(":") && SCHEME_RE.test(href))) return undefined;
  let cut = href.length;
  const q = href.indexOf("?");
  if (q >= 0 && q < cut) cut = q;
  const h = href.indexOf("#");
  if (h >= 0 && h < cut) cut = h;
  const head = cut < href.length ? href.slice(0, cut) : href;
  const path = stripLine(safeDecode(head));
  return path || undefined;
}

/// An inline code span that is a path: absolute, from home, `./` or `../` relative, or a
/// `file://` URL, with either a file name with an extension or a trailing slash (`/tmp/app.log`,
/// `~/repo/src/`, also with a space as in `Application Support`), optionally with a
/// `:line[:col]` suffix. Shell commands, globs and flags stay code.
export function codePath(text: string): string | undefined {
  if (!text.includes("/")) return undefined;
  const value = text.trim();
  if (value.length >= 7 && FILE_URL_RE.test(value)) {
    const path = linkPath(value);
    return path && isPathShape(path) ? path : undefined;
  }
  // `src/app.ts:12`: relative, as a compiler writes it, with its line (TEXT_LINK's last group).
  if (value.includes(":") && COMPILER_CODE_PATH_RE.test(value)) return stripLine(value);
  if (!ABSOLUTE_CODE_PATH_RE.test(value) || value.includes(" -")) return undefined;
  const path = stripLine(value);
  return isPathShape(path) ? path : undefined;
}

/// An inline code span that is a path from the session's folder with no `./` (`outputs/lab/a.html`,
/// `.github/workflows/ci.yml`): folders, a name and an extension, no line. `owner/name.js` reads the
/// same, so it draws as a chip only when the host finds the file (SiblingFileChip), else as code.
/// Its first folder has no dot inside, so `example.com/a.js` is not one.
export function relativeCodePath(text: string): string | undefined {
  if (!text.includes("/") || !text.includes(".")) return undefined;
  const value = text.trim();
  return RELATIVE_CODE_PATH_RE.test(value) ? value : undefined;
}

/// The one shape every written path has, in prose, code and links alike (D4): `/`, `~/`, `./` or
/// `../` first; a folder and a name (one name after `./`); and a file extension or a trailing
/// slash (a folder). `/usr`, `and/or` and `~/notes` stay text.
export function isPathShape(path: string): boolean {
  const len = path.length;
  if (len === 0) return false;
  let relative = false;
  const c0 = path.charCodeAt(0);
  if (c0 === 47) {
    // `/`
  } else if (c0 === 126 && path.charCodeAt(1) === 47) {
    // `~/`
  } else if (c0 === 46 && path.charCodeAt(1) === 47) {
    // `./`
    relative = true;
  } else if (c0 === 46 && path.charCodeAt(1) === 46 && path.charCodeAt(2) === 47) {
    // `../`
    relative = true;
  } else {
    return false;
  }
  let count = 0;
  let lastStart = 0;
  let lastEnd = 0;
  let pos = 0;
  while (pos < len) {
    const slash = path.indexOf("/", pos);
    const end = slash < 0 ? len : slash;
    const partLen = end - pos;
    if (partLen > 0) {
      let skip = false;
      if (partLen === 1) {
        const ch = path.charCodeAt(pos);
        skip = ch === 126 || ch === 46;
      } else if (partLen === 2) {
        skip = path.charCodeAt(pos) === 46 && path.charCodeAt(pos + 1) === 46;
      }
      if (!skip) {
        count += 1;
        lastStart = pos;
        lastEnd = end;
      }
    }
    if (slash < 0) break;
    pos = slash + 1;
  }
  if (count < (relative ? 1 : 2)) return false;
  if (path.charCodeAt(len - 1) === 47) return true;
  return FILE_EXT_RE.test(path.slice(lastStart, lastEnd));
}

/// A path or URL in plain reply text: `kind`, where it is and, for a path, the path to open (a
/// `file://` URL decoded, a line suffix dropped). Paths have the shape of `isPathShape` and no
/// spaces (prose has no quotes to bound one); a URL is http or https with a host. Trailing
/// sentence punctuation stays text.
/// `line`: the `:12` of `src/app.ts:12`, which the chip's label keeps.
export type TextLink = {
  kind: "path" | "url";
  start: number;
  end: number;
  value: string;
  path?: string;
  line?: number;
};

// Groups: a file URL; a path (a file with an extension and an optional line suffix, or a folder
// with its trailing slash that is not followed by more of a name); a web URL; a path relative to
// the session's folder written as a compiler does (`src/app.ts:12`), which needs its line suffix
// so `and/or.txt` stays prose. Its first folder has no dot inside, so `example.com/a.js:1` is not one.
// No link starts after a `+`: a long base64 run would retry a path at every `+/` (quadratic).
const TEXT_LINK =
  /(?<![\w/.:~@+-])(?:(file:\/\/(?:localhost)?\/[^\s<>()"'`]+)|((?:~|\.{1,2})?\/(?:[\w.@+-]+\/)+(?:[\w@+-][\w.@+-]*\.[A-Za-z0-9]{1,12}(?::\d+(?::\d+)?)?(?![\w/])|(?![\w@+-]|\.\w)))|(https?:\/\/[A-Za-z0-9][^\s<>()"'`]*)|(\.?[\w@+-]+\/(?:[\w.@+-]+\/)*[\w@+-][\w.@+-]*\.[A-Za-z0-9]{1,12}:\d+(?::\d+)?(?![\w/])))/g;

export function textLinks(text: string): TextLink[] {
  if (!text.includes("/")) return [];
  const out: TextLink[] = [];
  for (const match of text.matchAll(TEXT_LINK)) {
    let value = match[0];
    if (match[1] || match[3]) value = value.replace(TRAILING_LINK_PUNCT_RE, "");
    const start = match.index!;
    const end = start + value.length;
    if (match[3]) {
      if (HTTP_HOST_RE.test(value)) out.push({ kind: "url", start, end, value });
      continue;
    }
    if (match[4]) {
      out.push({ kind: "path", start, end, value, path: stripLine(value), line: lineOf(value) });
      continue;
    }
    const path = match[1] ? linkPath(value) : stripLine(value);
    const line = lineOf(value);
    if (path && isPathShape(path)) out.push({ kind: "path", start, end, value, path, ...(line ? { line } : {}) });
  }
  return out;
}

/// A file id only its provider opens: ChatGPT's library files (`libfile_…`) and its own file
/// addresses (`sediment://…`, `file-service://…`). An agent that hands one over hands over nothing
/// anyone here can open, so the chat names it as that, never as a file or an image.
const FOREIGN_FILE = /(?<![\w/])(?:libfile_[A-Za-z0-9]{8,}|(?:sediment|file-service):\/\/[\w.-]*[\w-])/g;

/// Its ids in order, at most `max + 1` of them: a caller with a cap learns it is passed without
/// collecting every id of a text made of ids.
export function foreignFileIds(text: string, max = Infinity): { start: number; end: number; value: string }[] {
  if (!text.includes("libfile_") && !text.includes("://")) return [];
  const out: { start: number; end: number; value: string }[] = [];
  for (const m of text.matchAll(FOREIGN_FILE)) {
    out.push({ start: m.index!, end: m.index! + m[0].length, value: m[0] });
    if (out.length > max) break;
  }
  return out;
}

/// `text` when it is one foreign file id and nothing else (a code span's text, an image's source).
export function foreignFileId(text: string): string | undefined {
  const [id, more] = foreignFileIds(text.trim(), 1);
  return id && !more && id.value === text.trim() ? id.value : undefined;
}

/// The line of a `:12` or `:12:4` suffix.
export function lineOf(value: string): number | undefined {
  if (!value.includes(":")) return undefined;
  const match = LINE_SUFFIX_RE.exec(value);
  const line = match && Number(match[1]);
  return line && line > 0 && line <= 10_000_000 ? line : undefined;
}

/// A raster image the pane draws as a thumbnail: PNG, JPEG, GIF or WebP, by file extension.
const IMAGE_FILE = /\.(?:png|jpe?g|gif|webp)$/i;

export function isImagePath(path: string): boolean {
  return IMAGE_FILE.test(path) && !isTemplatePath(path);
}

/// A path that is a template or placeholder, not a file: it holds `${`, `{{`, `<` or `>`, or a glob
/// `*` (`/src/${variant}-320.png`, `{{name}}.md`, `<file>.png`, `out/*.png`), as code or a command
/// line spells one. It stays plain text: no chip, no thumbnail, no Open (Leo, 2026-10-31: "THE OPEN
/// BUTTON DOESN'T WORK" on `${variant}-320.png`).
export function isTemplatePath(path: string): boolean {
  return TEMPLATE_PATH_RE.test(path);
}

/// An https address of a raster image (its path ends in an image extension), such as a PR's media
/// on raw.githubusercontent.com.
export function isImageUrl(url: string): boolean {
  if (url.length < 10) return false;
  let start = 0;
  while (start < url.length && url.charCodeAt(start) <= 32) start += 1;
  if (url.length - start < 10 || (url.charCodeAt(start) | 32) !== 104) return false;
  if (url.indexOf("\t", start) < 0 && url.indexOf("\n", start) < 0 && url.indexOf("\r", start) < 0) {
    if (
      (url.charCodeAt(start + 1) | 32) !== 116 ||
      (url.charCodeAt(start + 2) | 32) !== 116 ||
      (url.charCodeAt(start + 3) | 32) !== 112 ||
      (url.charCodeAt(start + 4) | 32) !== 115 ||
      url.charCodeAt(start + 5) !== 58
    )
      return false;
  }
  try {
    const parsed = new URL(url);
    return parsed.protocol === "https:" && IMAGE_FILE.test(parsed.pathname);
  } catch {
    return false;
  }
}

/// The path without a `:12` or `:12:4` line suffix (the open takes the file).
function stripLine(path: string): string {
  return path.includes(":") ? path.replace(STRIP_LINE_RE, "") : path;
}

function safeDecode(text: string): string {
  if (!text.includes("%")) return text;
  try {
    return decodeURIComponent(text);
  } catch {
    return text;
  }
}

/// Folders under a home folder that hold credentials, and secret file names (D4). The folders are
/// written down once for every chat pane in schemas/web-media/policy.json `local` (the hosts'
/// CmuxEgress WebMedia.deniedFolders); web-media-policy.test.ts fails when this list differs.
export const DENIED_FOLDERS: readonly string[] = [".ssh", ".gnupg", "Library/Keychains", ".aws", ".config/gh"];
const DENIED_FOLDER = new RegExp(
  `/(?:${DENIED_FOLDERS.map((folder) => folder.replaceAll(".", "\\.")).join("|")})(?:/|$)`,
);

function lastPathComponent(path: string): string {
  let end = path.length;
  while (end > 0 && path.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return "";
  const slash = path.lastIndexOf("/", end - 1);
  return path.slice(slash + 1, end);
}

/// Whether `path` is on the deny list: plain text, no action.
export function isDeniedPath(path: string): boolean {
  const name = lastPathComponent(path).toLowerCase();
  return DENIED_FOLDER.test(path) || name.endsWith(".pem") || name.endsWith(".key") || name.startsWith(".env");
}

/// The chip's name: the last component (a folder keeps its slash off).
export function pathName(path: string): string {
  return lastPathComponent(path) || path;
}

/// Where `file.open` shows the file: always a tab of the pane, which is cmux's file pages (the
/// markdown page for Markdown, the code editor page for any other text, a preview for images and
/// PDFs). They show a file as text and never run it, so a page type is safe there too.
export function openTarget(_path: string): "tab" {
  return "tab";
}
