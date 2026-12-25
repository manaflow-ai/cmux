// Verifies that static icon subsets used by lightweight first-party pages stay 100% verbatim
// with cmuxIcons.json, render identically to <Icon>, and keep the 438 kB icon pack out of their
// startup bundles.
import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { renderToStaticMarkup } from "react-dom/server";
import { CLOUD_PRICING_ICONS } from "../src/agent-session/acpmux/cloudPricingIcons";
import bundled from "../src/agent-session/acpmux/icons/cmuxIcons.json";
import { Icon } from "../src/agent-session/acpmux/icons/Icon";
import { SubsetIcon, type SubsetIconCatalog } from "../src/agent-session/acpmux/icons/SubsetIcon";
import { permissionIcon, SITE_PERMISSION_KINDS } from "../src/browser-chrome/page-info/model";
import { SITE_DATA_ICONS } from "../src/browser-chrome/page-info/siteDataIcons";
import { SITE_SETTINGS_ICONS } from "../src/browser-chrome/page-info/siteSettingsIcons";
import { ADD_DEVICE_ICONS } from "../src/pages/add-device/addDeviceIcons";
import { GITHUB_ICONS } from "../src/pages/github/githubIcons";
import { SIDEBAR_CHATS_ICONS } from "../src/pages/sidebar-chats/sidebarChatsIcons";
import { TASKS_ICONS } from "../src/pages/tasks/tasksIcons";

const normalizeIds = (html: string) => html.replace(/cmux-icon-[^"']+/g, "cmux-icon-ID");

const SUBSETS: readonly { label: string; catalog: SubsetIconCatalog }[] = [
  { label: "CLOUD_PRICING_ICONS", catalog: CLOUD_PRICING_ICONS },
  { label: "ADD_DEVICE_ICONS", catalog: ADD_DEVICE_ICONS },
  { label: "SITE_DATA_ICONS", catalog: SITE_DATA_ICONS },
  { label: "SITE_SETTINGS_ICONS", catalog: SITE_SETTINGS_ICONS },
  { label: "TASKS_ICONS", catalog: TASKS_ICONS },
  { label: "GITHUB_ICONS", catalog: GITHUB_ICONS },
  { label: "SIDEBAR_CHATS_ICONS", catalog: SIDEBAR_CHATS_ICONS },
];

test("every entry in all 7 lightweight page icon subsets matches cmuxIcons.json verbatim", () => {
  const fullCatalog = bundled.icons as Record<string, unknown>;
  for (const { label, catalog } of SUBSETS) {
    const entries = Object.entries(catalog);
    expect(entries.length).toBeGreaterThan(0);
    for (const [name, entry] of entries) {
      expect<unknown>(entry, `${label}["${name}"]`).toEqual(fullCatalog[name]);
    }
  }
});

test("SITE_SETTINGS_ICONS covers every SitePermissionKind (allowed and blocked)", () => {
  for (const kind of SITE_PERMISSION_KINDS) {
    for (const blocked of [false, true]) {
      const iconName = permissionIcon(kind, blocked);
      expect(Object.hasOwn(SITE_SETTINGS_ICONS, iconName), `missing ${iconName}`).toBe(true);
    }
  }
});

test("<SubsetIcon> renders byte-for-byte identically to <Icon> for every subset icon", () => {
  for (const { catalog } of SUBSETS) {
    for (const name of Object.keys(catalog)) {
      for (const row of [false, true]) {
        const subsetHtml = normalizeIds(
          renderToStaticMarkup(<SubsetIcon catalog={catalog} name={name} size={14} row={row} />),
        );
        const fullHtml = normalizeIds(renderToStaticMarkup(<Icon name={name} size={14} row={row} />));
        expect(subsetHtml).toBe(fullHtml);
      }
    }
  }
});

test("<SubsetIcon> falls back to icon.missing identically to <Icon> for unknown names", () => {
  const subsetHtml = normalizeIds(
    renderToStaticMarkup(<SubsetIcon catalog={GITHUB_ICONS} name="bubble.left.and.text.bubble.right" size={12} />),
  );
  const fullHtml = normalizeIds(renderToStaticMarkup(<Icon name="bubble.left.and.text.bubble.right" size={12} />));
  expect(subsetHtml).toBe(fullHtml);
});

test("lightweight page modules do not statically import the full icon pack", () => {
  const files = [
    "../src/agent-session/acpmux/CloudPricingCards.tsx",
    "../src/pages/add-device/AddDeviceSheetPage.tsx",
    "../src/browser-chrome/page-info/PageInfoWindowParts.tsx",
    "../src/browser-chrome/page-info/SiteDataWindow.tsx",
    "../src/browser-chrome/page-info/SiteSettingsWindow.tsx",
    "../src/pages/tasks/Glyphs.tsx",
    "../src/pages/tasks/TasksPage.tsx",
    "../src/pages/github/GitHubPage.tsx",
    "../src/pages/github/GitHubIssues.tsx",
    "../src/pages/github/ReadinessBlock.tsx",
    "../src/pages/sidebar-chats/SidebarChats.tsx",
  ];
  for (const rel of files) {
    const source = readFileSync(path.resolve(import.meta.dir, rel), "utf8");
    expect(source, rel).not.toContain('icons/Icon"');
    expect(source, rel).not.toContain("iconPack");
    expect(source, rel).not.toContain("cmuxIcons");
  }
});
