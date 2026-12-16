// Every provider mark keeps its brand colours, on light and on dark (Leo, 2026-11-30: "add back in the
// colors for stuff. i didnt tell you to white out the anthropic symbol, so dont white out the antigravity
// symbol"). The model picker's harness rail, the browser sidebar and the sidebar chat list passed `tint`,
// which paints a mark in the text colour (`currentColor`): Antigravity's rainbow Gemini sparkle came out
// a flat white. A mark whose brand is black and white (OpenAI's Blossom) draws black or white, never a
// muted grey; a coloured brand draws its own colours.
import { describe, expect, test } from "bun:test";
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative } from "node:path";
import { renderToStaticMarkup } from "react-dom/server";
import { AGENT_BRANDS, agentBrand, type AgentBrandSpec, type BrandTone } from "../src/agent-session/shared/agentBrand";
import { AgentMark } from "../src/agent-session/shared/AgentMark";
import { AGENT_BRAND_SMALL_POINT_SIZE } from "../src/agent-session/shared/agentBrands.generated";

const tone = (value: BrandTone, dark: boolean) => (typeof value === "string" ? value : dark ? value[0] : value[1]);
const paints = (html: string) =>
  [...html.matchAll(/\b(?:fill|stroke|stop-color)="([^"]+)"/gu)].map((match) => match[1]!).filter((p) => p !== "none");

const SURFACES = { dark: true, light: false } as const;

describe("every provider mark, light and dark", () => {
  for (const [id, spec] of Object.entries(AGENT_BRANDS) as [string, AgentBrandSpec][]) {
    // An agent's official mark (codex, claudecode) is drawn only with Official Agent Icons on, which a
    // static render never reads: shared/officialAgentIcons.test.tsx draws those in their colours.
    if (agentBrand(id) !== id) continue;
    for (const [surface, dark] of Object.entries(SURFACES)) {
      test(`${id} on ${surface} keeps its brand colours`, () => {
        const html = renderToStaticMarkup(<AgentMark agent={id} size={16} onDark={dark} />);
        const drawn = paints(html);
        expect(drawn.length).toBeGreaterThan(0);
        // A flat template tint: the mark in the text colour, its brand gone.
        expect(drawn).not.toContain("currentColor");
        expect(drawn).toContain(tone(spec.tone, dark));
        // At 16 px a traced mark may draw its owner's simpler art (AgentMark's `small`).
        const drawnPaths = spec.small && 16 <= AGENT_BRAND_SMALL_POINT_SIZE ? spec.small.paths : spec.paths;
        for (const path of drawnPaths) if (path.tone) expect(drawn).toContain(tone(path.tone, dark));
        if (spec.tile) expect(drawn).toContain(tone(spec.tile.tone, dark));
        if (spec.overlays?.length && drawnPaths === spec.paths) expect(html).toContain("<linearGradient");
      });
    }
  }

  test("Antigravity draws the Antigravity mark in colour, while Gemini keeps the Gemini sparkle", () => {
    for (const dark of [true, false]) {
      const agy = renderToStaticMarkup(<AgentMark agent="antigravity" size={16} onDark={dark} />);
      expect(agy).toContain('data-agent="antigravity"');
      expect(paints(agy)).toEqual(expect.arrayContaining(["#3186FF", "#08B962", "#F94543", "#FABC12"]));
      expect(paints(agy)).not.toContain(dark ? "#fff" : "#000");

      const gemini = renderToStaticMarkup(<AgentMark agent="gemini" size={16} onDark={dark} />);
      expect(gemini).toContain('data-agent="gemini"');
      expect(paints(gemini)).toEqual(expect.arrayContaining(["#3186FF", "#08B962", "#F94543", "#FABC12"]));
      expect(paints(gemini)).not.toContain(dark ? "#fff" : "#000");
    }
  });

  test("Claude keeps its clay, as it always did", () => {
    for (const dark of [true, false]) {
      expect(paints(renderToStaticMarkup(<AgentMark agent="claude" size={16} onDark={dark} />))).toContain("#D97757");
    }
  });
});

// The class: no provider surface passes `tint` to a mark. The one left draws OpenAI's Blossom, which its
// owner allows in black or white only ("Don't add any colors to the Blossom"), on the sign-in card's tile.
const TINT_ALLOWED = new Map([["src/pages/shared/signIn/DeviceSignInCard.tsx", 1]]);

function sources(dir: string): string[] {
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name);
    if (statSync(path).isDirectory()) return sources(path);
    return /\.tsx$/u.test(name) && !/\.(test|gallery)\.tsx$/u.test(name) ? [path] : [];
  });
}

test("no surface whites out provider marks with tint", () => {
  const root = new URL("..", import.meta.url).pathname;
  const found = new Map<string, number>();
  for (const path of sources(join(root, "src"))) {
    const text = readFileSync(path, "utf8");
    const hits = [...text.matchAll(/<(?:AgentMark|SessionMark)\b[^>]*?\btint\b[^>]*?\/?>/gsu)].length;
    if (hits) found.set(relative(root, path), hits);
  }
  expect(Object.fromEntries(found)).toEqual(Object.fromEntries(TINT_ALLOWED));
});
