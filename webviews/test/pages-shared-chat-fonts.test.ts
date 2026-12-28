// The first-party pages bundle rewrites `chatFonts/faces.ts` dynamic `.woff2` imports into
// same-origin `/chat-font/<Name>.woff2` URLs served by `SettingsChatFonts` from CmuxNextAgentPane
// chunks, eliminating the duplicate ~388 KiB copy of all 11 bundled faces in CmuxNextPages.
import { expect, test } from "bun:test";
import { build } from "esbuild";
import { readFileSync } from "node:fs";
import path from "node:path";
import {
  rewriteChatFacesSource,
  SHARED_CHAT_FONT_PREFIX,
  sharedChatFontsPlugin,
} from "../scripts/pages/sharedChatFontsPlugin.mjs";

const FACES_ENTRY = path.resolve(import.meta.dir, "../src/agent-session/acpmux/chatFonts/faces.ts");

test("sharedChatFontsPlugin omits all .woff2 binaries and emits zero per-font chunks", async () => {
  const result = await build({
    entryPoints: [FACES_ENTRY],
    bundle: true,
    splitting: true,
    format: "esm",
    write: false,
    outdir: "/out",
    metafile: true,
    loader: { ".woff2": "dataurl" },
    plugins: [sharedChatFontsPlugin()],
    logLevel: "silent",
  });

  const woffInputs = Object.keys(result.metafile.inputs).filter((input) => input.endsWith(".woff2"));
  expect(woffInputs).toEqual([]);

  const jsOutputs = result.outputFiles.filter((file) => file.path.endsWith(".js"));
  expect(jsOutputs).toHaveLength(1);

  const source = readFileSync(FACES_ENTRY, "utf8");
  const expectedStems = [...source.matchAll(/import\("\.\/([A-Za-z0-9_-]+)\.woff2"\)/g)].map((match) => match[1]);
  expect(expectedStems.length).toBeGreaterThanOrEqual(8);

  const bundled = jsOutputs[0].text;
  expect(bundled).not.toContain("data:font/woff2;base64,");
  for (const stem of expectedStems) {
    expect(bundled).toContain(`${SHARED_CHAT_FONT_PREFIX}${stem}.woff2`);
  }
});

test("rewriteChatFacesSource fails closed if .woff2 imports stop matching", () => {
  expect(() => rewriteChatFacesSource("export const empty = true;")).toThrow(/expected at least/);
  const source = readFileSync(FACES_ENTRY, "utf8");
  expect(() => rewriteChatFacesSource(`${source}\nimport "./Extra.woff2";`)).toThrow(/unexpected \.woff2 import/);
});
