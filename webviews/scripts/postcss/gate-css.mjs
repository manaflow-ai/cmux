// Runs the build's PostCSS plugins (postcss.config.mjs) over stylesheets in place, for the app's
// bundle scripts that build CSS with esbuild or by joining sheets, which never read that config.
// Every sheet these scripts build goes through the same plugins as a Vite-built one: the focus-ring gate
// (FOCUS-RING, focusRingGate.mjs), the list-subject keys (LIST-SUBJECT, keyListSubjects.mjs) and the
// `:has` split (HAS-LIST, splitHasLists.mjs). The list is read from the config, so a plugin added
// there reaches these sheets too.
//
//   bun scripts/postcss/gate-css.mjs <file.css>...
import { readFile, writeFile } from "node:fs/promises";
import config from "../../postcss.config.mjs";
import { gateCssSync } from "./cssBlocks.mjs";

const files = process.argv.slice(2);
if (!files.length) {
  console.error("usage: gate-css.mjs <file.css>...");
  process.exit(2);
}
for (const file of files) {
  const out = gateCssSync(await readFile(file, "utf8"), config.plugins, file);
  await writeFile(file, out);
}
