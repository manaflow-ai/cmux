// Host contract for cmux-page://cmux.markdown/ (plans/cmux-next/diff-host.md S6), via the cmuxPage bridge (pages/shared/pageClient):
//   - `cmux.markdown.config {}` answers `MarkdownConfig`: file, text, hash, read-only flag, terminal appearance, image/library bases;
//   - `cmux.markdown.save {path, text, baseHash}` writes if the file's hash is `baseHash` (null: only if absent), answers `{hash}`. Else fails `cmux.markdown.conflict` with `{hash, text}` or `{deleted: true}`; read-only fails `cmux.markdown.read_only`;
//   - stream `cmux.markdown.changes` sends `MarkdownChange` on disk changes, including the page's own saves (recognized by hash);
//   - stream `cmux.markdown.look` sends `MarkdownLook` when `markdown` settings (settings.ts), markdown/theme.css or terminal appearance change;
//   - `cmux.markdown.open {path}` (viewer-empty/ops.ts) opens a followed link's file in place (own back/forward history); saves, `changes` and link resolution then use that path;
//   - `cmux.markdown.openLink {path, href, kind, target?}` opens what the page can't show: "external" (http(s): cmux browser tab), "file" (`target` resolved path: file viewer), "mail" (mailto:/tel:: system handler), "app" (cmux:// deep links: inside cmux, never the system);
//   - `cmux.markdown.resolveLinks {from, paths}` answers `{links: {[path]: ResolvedLink}}` (exists, absolute path, kind) for decoded, fragment-free relative targets of `from`; the page batches and caches;
//   - `cmux.markdown.listFiles {from, prefix}` answers `{entries: string[]}`, relative paths under the file's folder matching `prefix` (directories end in "/"), for link completion;
//   - `cmux.markdown.loadRemoteImages {path}` needs the click's user gesture, grants only the document still at `path`, answers an unguessable `{remoteImageBase}`;
//   - `cmux.markdown.setTableWidths {path, value}` stores column widths (`SavedTableWidths`, tables.ts; null forgets) beside the file, never in its text: extended attribute, then app-side copy (MARKDOWN-TABLE-WIDTHS-DESIGN.md); config returns them as `tableWidths`. `cmux.markdown.contextTable {table}` reports the right-clicked table (index or null) for the native Reset Column Widths;
//   - `cmux.markdown.runBlock {path, command}` (runbook.ts) types `command` into a new terminal beside the page, in the file's git repo (else its folder); `cmux.markdown.runAll {path, prompt}` opens an agent chat there with `prompt`. Both need the click's gesture and this page's `path`;
//   - `cmux.markdown.history {canBack, canForward}` after each link-history change, for the omnibar's Back/Forward;
//   - page commands (cmux.page.command): `save` (Cmd-S), `back` (Cmd-[), `forward` (Cmd-]), `reload` (Cmd-R: re-read disk, keep scroll), `open` (`text` absolute path: new history entry), `link` (Cmd-K: popover on selection).
// Origin-served resources (strict PageCSP allows nothing else): `<assetBase><path relative to file's folder>` and `<assetBase>?path=<encoded absolute path>` local images; `<libBase>ondine.js`, `mermaid.js`, `vega.js` (vega.min.js then vega-lite.min.js) diagrams; `<remoteImageBase><base64url of URL>` guarded remote images, after the reader approves the document (or enables automatic loading).
import type { DiffViewerAppearance } from "../../appearance";

export const MARKDOWN_CONFIG_OP = "cmux.markdown.config";
export const MARKDOWN_SAVE_OP = "cmux.markdown.save";
export const MARKDOWN_RENAME_OP = "cmux.markdown.rename";
/** Page to host: `{path, text, baseHash}` after an edit (quit hook's unsaved state and draft). */
export const MARKDOWN_EDITED_OP = "cmux.markdown.edited";
/** Host to page: save pending edits now, answer `{dirty}` (before tab close or quit). */
export const MARKDOWN_FLUSH_OP = "cmux.markdown.flush";
/** Host to page: selection `{text, startLine?, endLine?}`, or null (viewer comment, viewer-comments-DESIGN.md). */
export const MARKDOWN_SELECTION_OP = "cmux.markdown.selection";
/** Page to host: `{change}`, a change to one of the page's annotations (`{op: "put", annotation}`,
 *  `{op: "remove", id}`, `{op: "send", annotation}`) for the chat that holds it, a new one for the chat
 *  that opened the file. */
export const MARKDOWN_ANNOTATE_OP = "cmux.markdown.annotate";
/** Page to host: `{}` answers the send dock's targets, `{targets: [{id, kind, name}], default}`: the window's
 *  chats and terminals, and Chief, with the chat the file's annotations go to as the default. */
export const MARKDOWN_SEND_TARGETS_OP = "cmux.markdown.sendTargets";
/** Page to host, on the person's click or ⌘Return: `{target?, annotations}` sends the file's annotations to
 *  target `target` (default: the routing's) as one message; fails when that pane is gone or refused. */
export const MARKDOWN_SEND_ALL_OP = "cmux.markdown.sendAll";
/** Host to page: `{annotations}`, the chats' annotations made in the shown file, at once and after each change. */
export const MARKDOWN_ANNOTATIONS_STREAM = "cmux.markdown.annotations";
/** Page to host: `{path, id}` deletes one viewer comment; the host re-sends the list. */
export const MARKDOWN_DELETE_COMMENT_OP = "cmux.markdown.deleteComment";
export const MARKDOWN_OPEN_LINK_OP = "cmux.markdown.openLink";
/** Page to host: `{canBack, canForward}` after each link-history change. */
export const MARKDOWN_HISTORY_OP = "cmux.markdown.history";
export const MARKDOWN_RESOLVE_LINKS_OP = "cmux.markdown.resolveLinks";
export const MARKDOWN_LIST_FILES_OP = "cmux.markdown.listFiles";
/** A user click approves guarded web images for the current document in this tab. */
export const MARKDOWN_LOAD_REMOTE_IMAGES_OP = "cmux.markdown.loadRemoteImages";
export const MARKDOWN_SET_TABLE_WIDTHS_OP = "cmux.markdown.setTableWidths";
export const MARKDOWN_CONTEXT_TABLE_OP = "cmux.markdown.contextTable";
/** Page to host: `{key, value}` stores one `markdown.*` setting (null resets) via the settings write path; the host re-sends the look. */
export const MARKDOWN_SET_PREFERENCE_OP = "cmux.markdown.setPreference";
/** Page to host: `{path, command}` from a Run button; needs the click's gesture (runbook.ts). */
export const MARKDOWN_RUN_BLOCK_OP = "cmux.markdown.runBlock";
/** Page to host: `{path, prompt}` from Run all: an agent chat in the file's repository. */
export const MARKDOWN_RUN_ALL_OP = "cmux.markdown.runAll";
export const MARKDOWN_CHANGES = "cmux.markdown.changes";
export const MARKDOWN_LOOK = "cmux.markdown.look";
export const MARKDOWN_CONFLICT = "cmux.markdown.conflict";
/** The file's machine can't answer (#25581, Cloud workspace file); `message` is the reason. */
export const MARKDOWN_UNAVAILABLE = "cmux.markdown.unavailable";

/** Why a file is read only (host FileReadOnlyReason): bad UTF-8, binary, unwritable, or chat transcript. `outside` only from an older host. */
export type MarkdownReadOnlyReason = "outside" | "encoding" | "binary" | "permission" | "transcript";

export interface MarkdownConfig {
  /** The file's absolute path. */
  path: string;
  /** The file's text (UTF-8); a host refuses or opens read only non-UTF-8 files. */
  text: string;
  /** The SHA-256 of the file's bytes, hex. */
  hash: string;
  /** The file's GitHub `origin` (`owner/repo`), if any. */
  githubRepository?: string;
  /** The native omnibar shows the full path (plans/cmux-next/markdown-omnibar-DESIGN.md), so the toolbar shows no file name. */
  omnibar?: boolean;
  /** The page may not save: see `readOnlyReason`. */
  readOnly?: boolean;
  /** Why the page may not save; the page names it. */
  readOnlyReason?: MarkdownReadOnlyReason;
  /** Recovered crash draft (R96), sent once: loaded as unsaved edits on `hash`. Ignored if read only or equal to `text`. */
  recoveredText?: string;
  /** Terminal appearance, as the diff viewer gets it. */
  appearance?: DiffViewerAppearance;
  /** URL prefix of the file's folder for relative images; without it they don't load. */
  assetBase?: string;
  /** URL prefix of the diagram libraries; without it diagrams show source only. */
  libBase?: string;
  /** URL prefix for remote (http, https) images, `<remoteImageBase><base64url of URL>`; without it they don't load (CSP allows only own origin). */
  remoteImageBase?: string;
  /** The `markdown` section of cmux.json (settings.ts `MarkdownSettings`), unparsed. */
  settings?: unknown;
  /** The file's saved table widths (`SavedTableWidths`, tables.ts), if any. */
  tableWidths?: unknown;
  /** The file's viewer comments, `{v: 1, comments: [...]}` (comments.ts). */
  comments?: unknown;
  /** `<cmux.json dir>/markdown/theme.css`, applied after settings; absent when missing. */
  themeCSS?: string;
}

/** `cmux.markdown.look` stream change: re-sent `markdown` settings, theme.css ("" once deleted) or terminal appearance. Absent keys keep their value; applied in place. */
export interface MarkdownLook {
  settings?: unknown;
  themeCSS?: string;
  appearance?: DiffViewerAppearance;
}

export interface MarkdownSaveResult {
  hash: string;
}

export interface MarkdownRenameResult {
  path: string;
}

/** A change of the file on disk: new `text`, or `deleted`. `unavailable` (hash null) reports the file's machine (#25581, Cloud workspace): reason while it can't answer, null once it can; file unchanged. */
export interface MarkdownChange {
  path: string;
  hash: string | null;
  text?: string;
  deleted?: boolean;
  unavailable?: string | null;
}

/** The details of a `cmux.markdown.conflict` error. */
export interface MarkdownConflict {
  hash: string | null;
  text?: string;
  deleted?: boolean;
}

/** The file part of a `cmux.markdown.open` answer (a `MarkdownConfig`). */
export interface MarkdownFile {
  path: string;
  text: string;
  hash: string;
  /** The file's GitHub `origin` (`owner/repo`), if any. */
  githubRepository?: string;
  readOnly?: boolean;
  readOnlyReason?: MarkdownReadOnlyReason;
  assetBase?: string;
  /** The file's own remote-image grant, table widths and viewer comments (as in config). */
  remoteImageBase?: string;
  tableWidths?: unknown;
  comments?: unknown;
}

export function isMarkdownConfig(value: unknown): value is MarkdownConfig {
  const config = value as Partial<MarkdownConfig> | null;
  return typeof config?.path === "string" && typeof config.text === "string" && typeof config.hash === "string";
}

/** Decoded local POSIX path of a `file://` URL (`file:///...` or `file://localhost/...`), or null for any other URL. */
export function parseFileURL(raw: string): string | null {
  const value = raw.trim();
  if (!/^file:\/\/(?:localhost)?\//i.test(value) || /[\u0000-\u001f\u007f]/.test(value)) return null;
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return null;
  }
  if (url.protocol !== "file:") return null;
  const host = url.hostname.toLowerCase();
  if (host !== "" && host !== "localhost") return null;
  if (url.username || url.password || url.port) return null;
  let pathname: string;
  try {
    pathname = decodeURIComponent(url.pathname);
  } catch {
    return null;
  }
  if (!pathname.startsWith("/") || /[\u0000-\u001f\u007f]/.test(pathname)) return null;
  return pathname;
}

function hasDotSegment(rawPath: string): boolean {
  return rawPath.split("/").some((segment) => {
    const decoded = safeDecode(segment);
    return decoded === ".." || decoded === ".";
  });
}

/** Normalized absolute local path from a `file://` URL or `/...` image src, or null if invalid/traversing. */
function absoluteLocalImagePath(value: string): string | null {
  const isFileURL = /^file:\/\/(?:localhost)?\//i.test(value);
  if (isFileURL) {
    const rawPath = value.replace(/^file:\/\/(?:localhost)?/i, "").replace(/[?#].*$/, "");
    if (hasDotSegment(rawPath)) return null;
  }
  const fromFileURL = parseFileURL(value);
  const decoded =
    fromFileURL !== null
      ? fromFileURL
      : value.startsWith("/") && !value.startsWith("//")
        ? value
            .replace(/[?#].*$/, "")
            .split("/")
            .map((segment) => safeDecode(segment))
            .join("/")
        : null;
  if (!decoded || !decoded.startsWith("/") || /[\u0000-\u001f\u007f]/.test(decoded)) return null;
  const segments = decoded.split("/").filter(Boolean);
  if (segments.length === 0 || segments.includes("..") || segments.includes(".")) return null;
  return `/${segments.join("/")}`;
}

/** Image URL for `src`: relative and local absolute/`file://` paths via the asset base, http(s) via the remote image base; empty before the reader approves the document, since returning the original URL would make privacy depend on CSP. */
export function resolveImageURL(src: string, assetBase: string | undefined, remoteImageBase?: string): string {
  const value = src.trim();
  if (!value) return "";
  if (/^(data:image\/|blob:)/i.test(value)) return value;
  if (/^https?:\/\//i.test(value)) return remoteImageBase ? remoteImageURL(value, remoteImageBase) : "";
  const absolute = absoluteLocalImagePath(value);
  if (absolute) return assetBase ? `${assetBase}?path=${encodeURIComponent(absolute)}` : "";
  if (/^[a-z][a-z0-9+.-]*:/i.test(value) || value.startsWith("//")) return "";
  if (!assetBase) return "";
  // Segments stay as written (encoded or not); `..` escapes are rejected.
  const path = value.replace(/[?#].*$/, "").replace(/^\.\//, "");
  if (path.startsWith("/") || path.split("/").includes("..")) return "";
  return (
    assetBase +
    path
      .split("/")
      .map((segment) => encodeURIComponent(safeDecode(segment)))
      .join("/")
  );
}

function safeDecode(segment: string): string {
  try {
    return decodeURIComponent(segment);
  } catch {
    return segment;
  }
}

/** `<base><base64url of normalized URL>`; the host decodes alike (RemoteImagePolicy). */
export function remoteImageURL(src: string, base: string): string {
  let href: string;
  try {
    href = new URL(src).href;
  } catch {
    return "";
  }
  const bytes = new TextEncoder().encode(href);
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return base + btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}
