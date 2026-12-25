// The agent pane does not load ui.css, so a `.ui-sr-only` span there had no rule and drew its words in
// the row: the composer status dot's aria-live line ("Codex didn't start") showed in the footer, wrapped
// beside the model chip (RFD 0128, managed capture 9e3a4b3cbfc241774a319ac2). composerLocation.css (in the
// pane's sheet) holds the rule; this fails if it goes while a pane component still uses the class. The status
// dot is gone (#70405); kit Row's labels, which the pane renders (mount.tsx), still use it.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";

const src = path.resolve(import.meta.dir, "../src");
const read = (file: string) => readFileSync(path.join(src, file), "utf8");

test("the pane's sheet hides .ui-sr-only as ui.css does", () => {
  expect(read("kit/Row.tsx")).toContain('className="ui-sr-only"');
  const styles = read("agent-session/acpmux/composerLocation.css");
  const rule = styles.match(/\.ui-sr-only\s*\{([^}]*)\}/);
  expect(rule).not.toBeNull();
  const body = rule?.[1] ?? "";
  for (const decl of ["position:absolute", "width:1px", "height:1px", "overflow:hidden", "clip-path:inset(50%)"]) {
    expect(body.replace(/\s+/g, "")).toContain(decl);
  }
});
