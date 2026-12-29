// Which calls read one file, and that file's full path (ReadLabel.tsx draws them). A harness's own
// read tool (Claude Code's Read, Codex's read, Gemini's read_file) or a shell line the action
// table names a read of one file (`sed -n 94,104p a.swift`, `cat a.swift`, commandActions.ts).
import type { AcpmuxActivity } from "../model";
import { canonicalCall } from "../toolNames";
import { toolImages } from "../toolImages";
import { editedPaths } from "../toolPaths";
import { singleFileRead } from "./commandActions";
import { commandFolder } from "./commandFolder";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

const failed = (tool: Tool) =>
  tool.status === "failed" ||
  (tool.exitCode !== undefined && tool.exitCode !== 0) ||
  tool.background?.state === "failed";

/// The one file `tool` read, as the call named it; undefined for any other call and for a failed read.
/// A shell counts only if the named step accounts for the entire line.
/// A call's snapshot never changes (an update makes a new one, as toolNames.ts `canonicalCall` reads it),
/// and the transcript's layout and its tool rows both group a live turn's calls on every record that
/// adds one (toolGroups.ts): each call's shell line is parsed once, not again per record.
const NO_READ_PATH = Symbol("no-read-path");
const READ_PATH = new WeakMap<Tool, string | typeof NO_READ_PATH>();
const CD_COMMAND = /(?:^|[;&|(]\s*)cd(?:\s|$)/;

export function readPath(tool: Tool): string | undefined {
  const cached = READ_PATH.get(tool);
  if (cached !== undefined) return cached === NO_READ_PATH ? undefined : cached;
  const path = readPathOf(tool);
  READ_PATH.set(tool, path === undefined ? NO_READ_PATH : path);
  return path;
}

function readPathOf(tool: Tool): string | undefined {
  if (failed(tool)) return undefined;
  if (tool.kind === "execute" && tool.command) return singleFileRead(tool.command);
  const path = harnessRead(tool);
  // A harness's parse of a shell line that kept its variable (Codex's "Read $f" at `$f`, for `for f in
  // a b; do cat $f; done`) reads as its command does, as its label does (toolPaths.ts `toolLabel`):
  // a row never shows a `$f` (Leo, 2026-11-21: "this is not a good enough tool call heading that we
  // have derived").
  if (path !== undefined && path.indexOf("$") >= 0 && UNEXPANDED.test(path))
    return tool.command ? singleFileRead(tool.command) : undefined;
  return path;
}

/// A `$name` or `${name}` a path shows as written.
const UNEXPANDED = /\$\{?[A-Za-z_]/;

function harnessRead(tool: Tool): string | undefined {
  // A failed read keeps its opening (a hook's reason shows only inside it), and a call that read
  // several files (Gemini's read_many_files) keeps its own row.
  // A read that returned an image (a screenshot, a PNG) opens to it, as its row did before.
  if (toolImages(tool).length > 0) return undefined;
  const call = canonicalCall(tool);
  if (call?.tool !== "read") return undefined;
  const paths = editedPaths(tool);
  if (paths.length > 1) return undefined;
  return paths[0] ?? call.input.path;
}

/// `path` as a full path for its hover: an absolute one as it is, a relative one from the chat's
/// folder. After any `cd` the line ran elsewhere (`cd ..`, `cd $D`, `cd /tmp;`), so the path shows as
/// the line wrote it.
export function readFullPath(path: string, tool: Tool, cwd?: string): string {
  const c0 = path.charCodeAt(0);
  if (c0 === 47 || c0 === 126 || !cwd) return path;
  const cmd = tool.command;
  if (cmd && (commandFolder(cmd).folder || (cmd.indexOf("cd") >= 0 && CD_COMMAND.test(cmd)))) return path;
  let cwdEnd = cwd.length;
  while (cwdEnd > 0 && cwd.charCodeAt(cwdEnd - 1) === 47) cwdEnd -= 1;
  const base = cwdEnd === cwd.length ? cwd : cwd.slice(0, cwdEnd);
  const rel = c0 === 46 && path.charCodeAt(1) === 47 ? path.slice(2) : path;
  return `${base}/${rel}`;
}
