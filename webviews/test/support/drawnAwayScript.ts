// The script the host runs in a page it parks drawn out of sight, read from its Swift source
// (PageWebView+DrawnAway.swift `drawnAwayScript`): the tests run what the app runs, so a change to the
// host's side is a change to what they check.
import { readFileSync } from "node:fs";
import path from "node:path";

const SOURCE = path.resolve(
  import.meta.dir,
  "../../../Packages/macOS/CmuxNext/Sources/CmuxNextPages/PageWebView+DrawnAway.swift",
);

/// The script as the host sends it for `away`.
export function drawnAwayScript(away: boolean): string {
  const swift = readFileSync(SOURCE, "utf8");
  const body = /static func drawnAwayScript\(_ away: Bool\) -> String \{\s*"""\n([\s\S]*?)\n\s*"""/.exec(swift)?.[1];
  if (!body) throw new Error("drawnAwayScript not found in PageWebView+DrawnAway.swift");
  const script = body.replace('\\(away ? "true" : "false")', away ? "true" : "false");
  if (script.includes("\\(")) throw new Error("drawnAwayScript has an interpolation this reader does not fill");
  return script;
}
