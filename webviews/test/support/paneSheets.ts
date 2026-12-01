// The chat's global sheets in cascade order, as src/chat/paneStyles.ts imports them (the gallery
// host reads the same list, dev-server/galleryHost.ts). Repo paths ("webviews/src/...").
import { readFileSync } from "node:fs";
import path from "node:path";

const WEBVIEWS = path.resolve(import.meta.dir, "../..");
const REPO = path.resolve(WEBVIEWS, "..");
const ENTRY = path.join(WEBVIEWS, "src/chat/paneStyles.ts");
let cached: string[] | undefined;

export function paneSheets(): string[] {
  if (cached) return [...cached];
  const text = readFileSync(ENTRY, "utf8");
  const sheets = [...text.matchAll(/^import "([^"]+\.css)";$/gm)].map((match) =>
    path.relative(REPO, path.resolve(path.dirname(ENTRY), match[1]!)),
  );
  if (sheets.length === 0) throw new Error("src/chat/paneStyles.ts lists no styles");
  cached = sheets;
  return [...cached];
}
