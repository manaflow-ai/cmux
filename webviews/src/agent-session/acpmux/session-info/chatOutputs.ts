// Session Info's Outputs: the files a chat made for the person, never its code edits (the Changes row
// has those). The Codex app's rule (ChatGPT.app 26.1029, its turn outputs: Lucas, 2026-11-06 "build
// codex rule"):
// - A document the replies point to: pdf, docx, pptx, xlsx, tex, as a Markdown link or as a path in
//   inline code (`/tmp/hello-pdf/hello-world.pdf`), which the pane draws as the same file chip
//   (chips/paths.ts `codePath`), or as a bare name (`test-file.pdf`), the chat's folder's. A shell
//   command that wrote a PDF in /tmp counts, since the reply points the person at it; a command in
//   inline code (`open /tmp/a.pdf`) is no path.
// - A file the host says is gone (made, then deleted) drops off (SessionInfo.tsx, useMissingPaths).
// - A file the agent created with its file tools whose kind is a deliverable: those documents, and
//   doc, ppt, xls, xlsm, csv, tsv, md, mdx and images.
// Code files never count, however they were made. Images and documents drawn in the chat itself are
// OutputsSection's own rows (the gallery, the artifacts).
import type { TurnFile } from "../diff";
import { codePath, linkPath } from "../chips/paths";
import { contentsUnknown, pathKey, type AcpmuxRow } from "../model";
import { homePath } from "../sessionList";
import { PrefixFold } from "../conversation/prefixFlatMap";

/// What a reply's link makes an output: a document.
const LINKED = new Set(["docx", "pdf", "pptx", "tex", "xlsx"]);
/// What a created file makes an output: a document, a sheet, notes or an image.
const DELIVERABLE = new Set([
  ...LINKED,
  "avif",
  "csv",
  "doc",
  "gif",
  "jpeg",
  "jpg",
  "md",
  "mdx",
  "png",
  "ppt",
  "tsv",
  "webp",
  "xls",
  "xlsm",
]);

/// One output file: its path, as the host opens it, and the path to show.
export type OutputFile = { path: string; displayPath: string };

const extension = (path: string) => {
  const name = path.slice(path.lastIndexOf("/") + 1);
  const dot = name.lastIndexOf(".");
  return dot > 0 ? name.slice(dot + 1).toLowerCase() : "";
};

const TRAILING_SLASHES_RE = /\/+$/;
const LEADING_DOT_SLASH_RE = /^\.\//;

/// `path` from the chat's folder when it is relative; `~` paths stay as written (the host expands them).
const absolute = (path: string, cwd: string | undefined) =>
  path.startsWith("/") || path.startsWith("~") || !cwd
    ? path
    : `${cwd.replace(TRAILING_SLASHES_RE, "")}/${path.replace(LEADING_DOT_SLASH_RE, "")}`;

/// The path shown: from the chat's folder when it is inside it, else from home.
function shown(path: string, cwd: string | undefined): string {
  const top = cwd?.replace(TRAILING_SLASHES_RE, "");
  if (top && path.startsWith(`${top}/`)) return path.slice(top.length + 1);
  return homePath(path);
}

/// The paths `text` points to, outside fenced code blocks: its Markdown links' and its inline code
/// paths.
const POINTED_FENCE_RE = /^\s{0,3}(?:```|~~~)/;
const POINTED_LINK_RE = /\[[^\]\n]*\]\(([^)\s]+)\)/g;
const POINTED_CODE_RE = /`([^`\n]+)`/g;
const BARE_FILE_RE = /^[\w@+-][\w.@+-]*\.[A-Za-z0-9]{1,8}$/;

function pointedPaths(text: string): string[] {
  if (text.indexOf("[") < 0 && text.indexOf("`") < 0) return [];
  const targets: string[] = [];
  let fenced = false;
  const len = text.length;
  for (let start = 0; start <= len;) {
    const nl = text.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    const line = text.slice(start, end);
    start = nl < 0 ? len + 1 : nl + 1;
    if ((line.indexOf("```") >= 0 || line.indexOf("~~~") >= 0) && POINTED_FENCE_RE.test(line)) {
      fenced = !fenced;
      continue;
    }
    if (fenced) continue;
    if (line.indexOf("[") >= 0 && line.indexOf("](") >= 0) {
      POINTED_LINK_RE.lastIndex = 0;
      let match: RegExpExecArray | null;
      while ((match = POINTED_LINK_RE.exec(line)) !== null) {
        const path = linkPath(match[1]!);
        if (path) targets.push(path);
      }
    }
    if (line.indexOf("`") >= 0) {
      POINTED_CODE_RE.lastIndex = 0;
      let match: RegExpExecArray | null;
      while ((match = POINTED_CODE_RE.exec(line)) !== null) {
        const code = match[1]!.trim();
        // A bare file name (`test-file.pdf`) is the chat's folder's, as the reply means it.
        const path = codePath(code) ?? (BARE_FILE_RE.test(code) ? code : undefined);
        if (path) targets.push(path);
      }
    }
  }
  return targets;
}

/// What one row gives Outputs, kept per row object (a row is replaced, never changed, when it grows:
/// direct.ts bumps its version), so an update reads only its new and changed rows: a reply's pointed
/// paths, and its file tools' changes, without diffing them (`turnFiles` diffs every edit, which
/// Outputs never shows, and that cost grew with the chat's history on every streamed update).
type RowOutputs = { text?: string; items?: unknown; pointed: string[]; changes: Change[] };
/// A file tool's change, as `turnFiles` (diff.ts `toolFiles`, `known`) counts it: `hides` marks its
/// file's net change unknown, `skip` is a failed Write that wrote nothing.
type Change = { key: string; path: string; created: boolean; hides: boolean; skip: boolean };
const perRow = new WeakMap<AcpmuxRow, RowOutputs>();

function rowOutputs(row: AcpmuxRow): RowOutputs {
  const kept = perRow.get(row);
  if (kept && kept.text === row.text && kept.items === row.items) return kept;
  const changes: Change[] = [];
  if (row.kind === "activity")
    for (const item of row.items ?? []) {
      const tool = item.tool;
      // An edit still waiting for its permission has changed nothing yet.
      if (!tool || tool.status === "pending") continue;
      for (const change of tool.diffs ?? []) {
        const unknown = contentsUnknown(change);
        changes.push({
          key: pathKey(change),
          path: change.path,
          // A fragment has no whole-file text, so a missing old text is not proof of a new file.
          created: change.oldText == null && !change.fragment,
          hides: unknown && tool.status !== "failed",
          skip: unknown && tool.status === "failed",
        });
      }
    }
  const outputs: RowOutputs = {
    text: row.text,
    items: row.items,
    pointed: row.kind === "assistant" && row.text ? pointedPaths(row.text) : [],
    changes,
  };
  perRow.set(row, outputs);
  return outputs;
}

/// The files the chat's file tools changed, each once under its first edit's spelling, as
/// `turnFiles` lists them, with only what Outputs reads.
function changedFiles(rows: readonly RowOutputs[]): Pick<TurnFile, "path" | "created" | "deleted">[] {
  const hidden = new Set<string>();
  for (const row of rows) for (const change of row.changes) if (change.hides) hidden.add(change.key);
  const seen = new Set<string>();
  const out: Pick<TurnFile, "path" | "created" | "deleted">[] = [];
  for (const row of rows) {
    for (const change of row.changes) {
      if (!change.skip && !hidden.has(change.key) && !seen.has(change.key)) {
        seen.add(change.key);
        out.push({ path: change.path, created: change.created });
      }
    }
  }
  return out;
}

/// The chat's output files, oldest first, each once: the documents its replies link to, then the
/// deliverables its file tools created. `created` stands in for the file tools' files (tests).
export function chatOutputs(
  rows: readonly AcpmuxRow[],
  cwd: string | undefined,
  created?: readonly Pick<TurnFile, "path" | "created" | "deleted">[],
): OutputFile[] {
  if (created) return outputsOf(rows.map(rowOutputs), cwd, created);
  // Read on every update while Session Info shows: the rows again only past the prefix an update
  // kept, and the files listed again only when what the rows found changed (PrefixFold), one fold
  // per folder.
  const key = cwd ?? "";
  let fold = folds.get(key);
  if (fold) {
    folds.delete(key);
    folds.set(key, fold);
  } else {
    // A page shows a few folders' chats: evict only the least-recently-used folder past 8.
    if (folds.size >= 8) folds.delete(folds.keys().next().value!);
    folds.set(key, (fold = new PrefixFold(rowFound, (found) => outputsOf(found, cwd))));
  }
  return fold.read(rows);
}
const folds = new Map<string, PrefixFold<AcpmuxRow, RowOutputs, OutputFile[]>>();
const NOTHING: readonly RowOutputs[] = [];
/// A row's outputs when it has any, as the fold's one item for it.
function rowFound(row: AcpmuxRow): readonly RowOutputs[] {
  if (row.kind !== "activity" && row.kind !== "assistant") return NOTHING;
  const found = rowOutputs(row);
  return found.pointed.length || found.changes.length ? [found] : NOTHING;
}

function outputsOf(
  each: readonly RowOutputs[],
  cwd: string | undefined,
  created?: readonly Pick<TurnFile, "path" | "created" | "deleted">[],
): OutputFile[] {
  const seen = new Set<string>();
  const out: OutputFile[] = [];
  const add = (path: string) => {
    if (seen.has(path)) return;
    seen.add(path);
    out.push({ path, displayPath: shown(path, cwd) });
  };
  for (const row of each) for (const path of row.pointed) if (LINKED.has(extension(path))) add(absolute(path, cwd));
  for (const file of created ?? changedFiles(each))
    if (file.created && !file.deleted && DELIVERABLE.has(extension(file.path))) add(absolute(file.path, cwd));
  return out;
}
