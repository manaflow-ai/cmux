// Verifies that the lightweight sidebar-chats icon subset stays 100% identical to cmuxIcons.json
// and renders identically to <Icon>, and that the unpacked first-window pages setup-card and
// sidebar-chats do not statically pull the 442 kB icon pack into their startup bundles.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { renderToStaticMarkup } from "react-dom/server";
import bundled from "../src/agent-session/acpmux/icons/cmuxIcons.json";
import custom from "../src/agent-session/acpmux/icons/cmuxIconsCustom.json";
import { Icon } from "../src/agent-session/acpmux/icons/Icon";
import { SidebarChatIcon } from "../src/pages/sidebar-chats/SidebarChatIcon";
import { SIDEBAR_CHAT_ICONS, type SidebarChatIconName } from "../src/pages/sidebar-chats/sidebarChatIcons";

const webviews = path.resolve(import.meta.dir, "..");
const normalizeIds = (html: string) => html.replace(/cmux-icon-[^"']+/g, "cmux-icon-ID");

const classicJsx = { compilerOptions: { jsx: "react" as const } };
const transpilers = {
  ts: new Bun.Transpiler({ loader: "ts", tsconfig: classicJsx }),
  tsx: new Bun.Transpiler({ loader: "tsx", tsconfig: classicJsx }),
};

function staticClosure(start: string): Set<string> {
  const seen = new Set([start]);
  const queue = [start];
  while (queue.length) {
    const file = queue.shift()!;
    const ext = path.extname(file);
    if (ext !== ".ts" && ext !== ".tsx") continue;
    const imports = transpilers[ext === ".tsx" ? "tsx" : "ts"].scanImports(readFileSync(file, "utf8"));
    for (const item of imports) {
      if (item.kind !== "import-statement" || !item.path.startsWith(".")) continue;
      let resolved: string;
      try {
        resolved = Bun.resolveSync(item.path, path.dirname(file));
      } catch {
        continue;
      }
      if (seen.has(resolved) || resolved.includes("/node_modules/")) continue;
      seen.add(resolved);
      queue.push(resolved);
    }
  }
  return seen;
}

test("every entry in SIDEBAR_CHAT_ICONS matches cmuxIcons.json verbatim and has no custom override", () => {
  const catalog = bundled.icons as Record<string, unknown>;
  const customCatalog = custom.icons as Record<string, unknown>;
  for (const [name, entry] of Object.entries(SIDEBAR_CHAT_ICONS)) {
    expect<unknown>(entry).toEqual(catalog[name]);
    expect(Object.hasOwn(customCatalog, name)).toBe(false);
  }
});

test("<SidebarChatIcon> renders identically to <Icon> for every sidebar-chats icon", () => {
  for (const name of Object.keys(SIDEBAR_CHAT_ICONS) as SidebarChatIconName[]) {
    for (const size of [10, 12, 14, 16]) {
      for (const row of [false, true]) {
        const a = normalizeIds(renderToStaticMarkup(<SidebarChatIcon name={name} size={size} row={row} />));
        const b = normalizeIds(renderToStaticMarkup(<Icon name={name} size={size} row={row} />));
        expect(a).toBe(b);
      }
    }
  }
});

test("setup-card and sidebar-chats startup closures do not statically import cmuxIcons.json", () => {
  for (const rel of ["src/pages/setup-card/main.tsx", "src/pages/sidebar-chats/main.tsx"]) {
    const closure = staticClosure(path.join(webviews, rel));
    expect(closure.size).toBeGreaterThan(5);
    expect([...closure].some((file) => file.endsWith("icons/cmuxIcons.json"))).toBe(false);
    expect([...closure].some((file) => file.endsWith("icons/cmuxIconsCustom.json"))).toBe(false);
    expect([...closure].some((file) => file.endsWith("icons/iconPack.ts"))).toBe(false);
  }
});
