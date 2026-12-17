// Verifies that the lightweight viewer icon subset (src/agent-session/acpmux/icons/viewerIcons.ts)
// stays 100% identical to cmuxIcons.json and renders identically to <Icon>, while keeping the
// 462 kB icon pack out of viewer annotation overlays (chunks/pagePopupHost.mjs).
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { renderToStaticMarkup } from "react-dom/server";
import bundled from "../src/agent-session/acpmux/icons/cmuxIcons.json";
import { Icon } from "../src/agent-session/acpmux/icons/Icon";
import { ViewerIcon } from "../src/agent-session/acpmux/icons/ViewerIcon";
import { VIEWER_ICONS, type ViewerIconName } from "../src/agent-session/acpmux/icons/viewerIcons";

const normalizeIds = (html: string) => html.replace(/cmux-icon-[^"']+/g, "cmux-icon-ID");

test("every entry in VIEWER_ICONS matches cmuxIcons.json verbatim", () => {
  const catalog = bundled.icons as Record<string, unknown>;
  for (const [name, entry] of Object.entries(VIEWER_ICONS)) {
    expect<unknown>(entry).toEqual(catalog[name]);
  }
});

test("<ViewerIcon> renders identically to <Icon> for every viewer icon", () => {
  for (const name of Object.keys(VIEWER_ICONS) as ViewerIconName[]) {
    for (const size of [12, 14, 16]) {
      const a = normalizeIds(renderToStaticMarkup(<ViewerIcon name={name} size={size} />));
      const b = normalizeIds(renderToStaticMarkup(<Icon name={name} size={size} />));
      expect(a).toBe(b);
    }
  }
});

test("AnnotationOverlay and ViewerSendDock do not statically import the full icon pack", () => {
  for (const rel of ["../src/annotations/AnnotationOverlay.tsx", "../src/annotations/ViewerSendDock.tsx"]) {
    const source = readFileSync(path.resolve(import.meta.dir, rel), "utf8");
    expect(source).not.toContain('icons/Icon"');
    expect(source).not.toContain("iconPack");
    expect(source).not.toContain("cmuxIcons");
  }
});
