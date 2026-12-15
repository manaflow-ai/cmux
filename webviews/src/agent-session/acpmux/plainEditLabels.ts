import { contentsUnknown, pathKey, toolCanonical, type AcpmuxActivity, type PlainEditLabel } from "./modelTypes";
import { editedPaths } from "./toolPaths";

/// How diffless edits list in the edited-files card: each path named once (toolPaths.ts), and one "Unknown file"
/// entry per call naming none. A Write with unknown old contents (`contentsUnknown`) lists its diff's path the same
/// way. `failed`: only failed calls named it. Never the tool input itself. Paths match by `pathKey`; an entry
/// carries the canonical path when there is one.
export function plainEditLabels(items: readonly AcpmuxActivity[]): PlainEditLabel[] {
  const out: PlainEditLabel[] = [];
  const at = new Map<string, number>();
  items.forEach((item, index) => {
    // An edit awaiting permission has changed nothing yet.
    const tool = item.tool;
    if (!tool || tool.status === "pending") return;
    const diffs = tool.diffs ?? [];
    const failed = tool.status === "failed";
    const mark = failed ? { failed: true as const } : {};
    const files = diffs.length
      ? diffs.filter(contentsUnknown)
      : editedPaths(tool).map((path) => ({
          path,
          canonical: toolCanonical(tool, path),
        }));
    if (!diffs.length && !files.length) out.push({ key: `unknown-${tool.id}-${index}`, ...mark });
    for (const file of files) {
      const key = pathKey(file);
      const listed = at.get(key);
      const entry = {
        key: `path-${key}`,
        path: file.path,
        ...(file.canonical ? { canonical: file.canonical } : {}),
      };
      if (listed === undefined) {
        at.set(key, out.length);
        out.push({ ...entry, ...mark });
      } else if (!failed) out[listed] = entry;
    }
  });
  return out;
}
