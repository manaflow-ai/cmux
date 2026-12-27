// A build host may reach its checkout through a symlink. esbuild names the modules by their real paths, so the pane's
// entry was not found among them and pane.css was written in path order: acpmux/styles.css's base `.acpmux-row` then
// came after conversation.css's, and every chat's rows stood 14 px left of the composer's column.
import { expect, setDefaultTimeout, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, symlinkSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { paneSheets } from "./support/paneSheets";

setDefaultTimeout(180_000);

const REPO = path.resolve(import.meta.dir, "../..");

test("the pane's sheets keep their order in a checkout reached through a symlink", () => {
  const work = mkdtempSync(path.join(tmpdir(), "cmux-sheet-order-"));
  try {
    symlinkSync(REPO, path.join(work, "checkout"));
    const webviews = path.join(work, "checkout/webviews");
    const list = path.join(work, "sheets.txt");
    // The build script's own command (scripts/cmux-next/build-agent-pane-web.sh), whose paths are whole.
    const bundle = spawnSync(
      "bun",
      [
        "scripts/agent-pane/bundle.mjs",
        path.join(webviews, "src/agent-session/acpmux/dev.tsx"),
        path.join(webviews, "src/agent-session/acpmux/shiki"),
        path.join(work, "order/dev.js"),
        "--split",
        "--css-inputs",
        list,
        "--css-inputs-only",
      ],
      { cwd: webviews, encoding: "utf8" },
    );
    expect(bundle.status, bundle.stderr).toBe(0);
    const sheets = readFileSync(list, "utf8")
      .split("\n")
      .filter(Boolean)
      .map((sheet) => path.join("webviews", sheet));
    expect(sheets).toEqual(paneSheets());
    const at = (name: string) => sheets.indexOf(`webviews/src/agent-session/acpmux/${name}`);
    expect(at("conversation/conversation.css")).toBeGreaterThan(at("styles.css"));
  } finally {
    rmSync(work, { recursive: true, force: true });
  }
});
