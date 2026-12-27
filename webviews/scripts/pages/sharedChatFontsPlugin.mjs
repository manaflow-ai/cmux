// esbuild plugin for first-party pages (`webviews/scripts/pages/bundle.mjs`):
// The agent pane (`CmuxNextAgentPane`) already ships all bundled chat UI `.woff2` faces inside
// `agent-pane/chunks/<Name>-<hash>.js(.deflate)`. Settings (`cmux-page://cmux.settings/`) is the
// only page that imports `chatFonts/faces.ts` (for the Interface Font preview tiles); inlining a
// second base64 copy of all 11 faces into `pages/__shared/` duplicates ~388 KiB logical (~414 KiB
// APFS blocks) of identical `.woff2` bytes.
//
// Rewrite `chatFonts/faces.ts` per-face dynamic `.woff2` imports during the pages bundle build to
// resolve directly to `"/chat-font/<Name>.woff2"`, which `ChatFontChunkReader` serves from the
// bundled `CmuxNextAgentPane` chunks under `cmux-page://cmux.settings/chat-font/<Name>.woff2`
// (`PageCSP` already allows `font-src 'self' data:`). `chatFonts/faces.ts` itself stays untouched
// so `agent-pane`, standalone `acpmux`, Vite dev, and `chat-font-faces-chunks.test.ts` keep their
// self-contained `data:` URL chunks.
import { readFileSync } from "node:fs";
import path from "node:path";

const FACES_SUFFIX = `${path.sep}agent-session${path.sep}acpmux${path.sep}chatFonts${path.sep}faces.ts`;
const WOFF2_IMPORT = /import\(\s*["']\.\/([A-Za-z0-9_-]+)\.woff2["']\s*\)/g;
const MIN_EXPECTED_FACES = 8;

/** Prefix served by `ChatFontChunkReader` (`PageDescriptor.settings.dynamicPrefixes`). */
export const SHARED_CHAT_FONT_PREFIX = "/chat-font/";

/**
 * Rewrites `chatFonts/faces.ts` dynamic `.woff2` imports into same-origin `/chat-font/<Name>.woff2`
 * URLs for the macOS first-party pages bundle.
 */
export function rewriteChatFacesSource(source) {
  let replaced = 0;
  const rewritten = source.replace(WOFF2_IMPORT, (_, stem) => {
    replaced += 1;
    return `Promise.resolve({ default: ${JSON.stringify(`${SHARED_CHAT_FONT_PREFIX}${stem}.woff2`)} })`;
  });
  if (replaced < MIN_EXPECTED_FACES) {
    throw new Error(
      `sharedChatFontsPlugin: expected at least ${MIN_EXPECTED_FACES} .woff2 imports in chatFonts/faces.ts, found ${replaced}`,
    );
  }
  if (/(?:import|from)\s*\(?\s*["'][^"']*\.woff2["']/.test(rewritten)) {
    throw new Error("sharedChatFontsPlugin: unexpected .woff2 import left in chatFonts/faces.ts; update the pattern");
  }
  return { rewritten, replaced };
}

export function sharedChatFontsPlugin() {
  return {
    name: "shared-chat-fonts",
    setup(build) {
      build.onLoad({ filter: /chatFonts[\\/]faces\.ts$/ }, (args) => {
        if (!path.resolve(args.path).endsWith(FACES_SUFFIX)) return null;
        const source = readFileSync(args.path, "utf8");
        const { rewritten } = rewriteChatFacesSource(source);
        return {
          contents: rewritten,
          loader: "ts",
          resolveDir: path.dirname(args.path),
        };
      });
    },
  };
}
