// The composer's corner is one token, --grid-composer-corner (schemas/layout-grid composer-corner, 16 at
// Default; a look restates it: codex 22, studio 20, lamina 8). RFD 0207 (audit item 8) deleted the two
// names that disagreed with it: --ds-radius-composer (design-scale's stale 18) and --grid-composer-radius.
// This fails when either is declared or read again where a corner can live: the webviews, the looks and
// recipes, the schemas and the Swift packages. Prose (a doc naming the old token) is not a use, so only `name:`, `var(name)` and
// `var(name, ...)` count.
import { expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const repo = fileURLToPath(new URL("../..", import.meta.url));
const RETIRED = ["--ds-radius-composer", "--grid-composer-radius"];
const PLACES = ["webviews", "examples", "schemas", "Packages", "cmux-tui/crates/cmux-customize-recipes"];

test("no file declares or reads a retired composer corner token", () => {
  const pattern = `(${RETIRED.join("|")})[[:space:]]*[:),]`;
  let hits = "";
  try {
    hits = execFileSync("git", ["grep", "-n", "-E", "-e", pattern, "--", ...PLACES, ":!*.md"], {
      cwd: repo,
      encoding: "utf8",
    });
  } catch (error) {
    // git grep exits 1 when nothing matches.
    if ((error as { status?: number }).status !== 1) throw error;
  }
  expect(hits.trim(), "use --grid-composer-corner (RFD 0207)").toBe("");
}, 60_000);

test("the one token is what the base and the composer declare", () => {
  const desktop = execFileSync(
    "git",
    ["grep", "-h", "--", "--grid-composer-corner:", "webviews/src/pages/shared/desktop.css"],
    {
      cwd: repo,
      encoding: "utf8",
    },
  );
  expect(desktop).toContain("calc(16px * var(--cmux-interface-scale, 1))");
});
