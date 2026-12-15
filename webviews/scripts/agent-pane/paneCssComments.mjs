// The agent page's sheet ships without its source comments or redundant whitespace. Source
// comments were 638 KB of the 1.96 MB pane.css and indentation/newlines were another ~191 KB,
// all tokenized by every renderer before the first style pass (Blink's ParseAuthorStyleSheet).
// Only comments (except `/*!` legal notices, e.g. Tailwind's) and insignificant whitespace go
// (`minifyWhitespace: true`, without syntax/identifier rewrites): rules, values, and order stay
// untouched. Using esbuild's native CSS printer also makes this build step ~10x faster than
// walking a PostCSS AST.
//
//   bun scripts/agent-pane/paneCssComments.mjs pane.css   # rewrites the file in place
import { transformSync } from "esbuild";
import { readFile, writeFile } from "node:fs/promises";

/** `css` with every non-`/*!` comment and redundant whitespace removed, keeping rules intact. */
export function withoutComments(css) {
  return transformSync(css, { loader: "css", minifyWhitespace: true, legalComments: "inline" }).code;
}

if (import.meta.main ?? process.argv[1]?.endsWith("paneCssComments.mjs")) {
  const files = process.argv.slice(2);
  if (!files.length) {
    console.error("usage: paneCssComments.mjs <file.css>...");
    process.exit(2);
  }
  for (const file of files) await writeFile(file, withoutComments(await readFile(file, "utf8")));
}
