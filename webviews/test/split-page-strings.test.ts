import { describe, expect, test } from "bun:test";
import { build } from "esbuild";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { Window as HappyWindow } from "happy-dom";
import {
  assertSplitStringsIsolated,
  createSplitStringsPlugin,
  parseSplitPages,
} from "../scripts/pages/splitStringsPlugin.mjs";
import { setAppLanguage } from "../src/pages/shared/appLanguage";
import type { ReactNode } from "react";
import type { Root } from "react-dom/client";
import { EmojiRecord } from "../src/icon-picker/emojiData";
import { PickerStore } from "../src/icon-picker/store";
import { createStrings } from "../src/pages/shared/i18n";
import { renderLocalized } from "../src/pages/shared/localizedRoot";

describe("splitStringsPlugin", () => {
  test("parseSplitPages intersects with built pages and deduplicates", () => {
    expect(parseSplitPages("cloud apps cloud missing", ["apps", "cloud", "files"])).toEqual(["cloud", "apps"]);
    expect(parseSplitPages("", ["apps"])).toEqual([]);
    expect(parseSplitPages(undefined, ["apps"])).toEqual([]);
  });

  test("replaces split page strings with live window globals and rejects cross-page imports", async () => {
    const tmp = mkdtempSync(path.join(os.tmpdir(), "split-strings-plugin-"));
    try {
      const srcRoot = path.join(tmp, "src");
      const outdir = path.join(tmp, "out");
      mkdirSync(path.join(srcRoot, "pages/alpha/generated"), { recursive: true });
      mkdirSync(path.join(srcRoot, "pages/beta/generated"), { recursive: true });

      writeFileSync(
        path.join(srcRoot, "pages/alpha/generated/strings.json"),
        JSON.stringify({ en: { title: "Alpha" }, de: { title: "AlphaDE" } }),
      );
      writeFileSync(
        path.join(srcRoot, "pages/alpha/generated/pane-strings.json"),
        JSON.stringify({ en: { pane: "Pane" }, de: { pane: "PaneDE" } }),
      );
      writeFileSync(
        path.join(srcRoot, "pages/beta/generated/strings.json"),
        JSON.stringify({ en: { title: "Beta" }, de: { title: "BetaDE" } }),
      );
      writeFileSync(
        path.join(srcRoot, "pages/alpha/main.tsx"),
        'import s from "./generated/strings.json"; import p from "./generated/pane-strings.json"; console.log(s, p);\n',
      );
      writeFileSync(
        path.join(srcRoot, "pages/beta/main.tsx"),
        'import s from "./generated/strings.json"; console.log(s);\n',
      );

      const split = createSplitStringsPlugin({
        splitPages: ["alpha"],
        splitPanePages: ["alpha"],
        srcRoot,
      });

      const ok = await build({
        entryPoints: {
          "alpha/app": path.join(srcRoot, "pages/alpha/main.tsx"),
          "beta/app": path.join(srcRoot, "pages/beta/main.tsx"),
        },
        outdir,
        bundle: true,
        splitting: true,
        format: "esm",
        metafile: true,
        plugins: [split.plugin],
      });

      assertSplitStringsIsolated({
        metafile: ok.metafile,
        pages: ["alpha", "beta"],
        outdir,
        targets: split.targets,
      });

      const alphaJs = readFileSync(path.join(outdir, "alpha/app.js"), "utf8");
      const betaJs = readFileSync(path.join(outdir, "beta/app.js"), "utf8");
      expect(alphaJs).toContain("__cmuxStrings");
      expect(alphaJs).toContain("__cmuxPaneStrings");
      expect(alphaJs).not.toContain("AlphaDE");
      expect(alphaJs).not.toContain("PaneDE");
      expect(betaJs).toContain("BetaDE");

      // Cross-page import of alpha's split strings from beta must fail the isolation check.
      writeFileSync(
        path.join(srcRoot, "pages/beta/main.tsx"),
        'import s from "../alpha/generated/strings.json"; console.log(s);\n',
      );
      const badOut = path.join(tmp, "out-bad");
      const bad = await build({
        entryPoints: {
          "alpha/app": path.join(srcRoot, "pages/alpha/main.tsx"),
          "beta/app": path.join(srcRoot, "pages/beta/main.tsx"),
        },
        outdir: badOut,
        bundle: true,
        splitting: true,
        format: "esm",
        metafile: true,
        plugins: [split.plugin],
      });

      expect(() =>
        assertSplitStringsIsolated({
          metafile: bad.metafile,
          pages: ["alpha", "beta"],
          outdir: badOut,
          targets: split.targets,
        }),
      ).toThrow(/belongs to page "alpha" but is also imported by beta/);
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  });
});

describe("followDocumentLanguage with split string tables", () => {
  test("updates lang and rtl dir after a new locale is added to the live table", async () => {
    const win = new HappyWindow();
    const prevDoc = globalThis.document;
    const prevWin = globalThis.window;
    globalThis.document = win.document as unknown as Document;
    globalThis.window = win as unknown as Window & typeof globalThis;
    try {
      await setAppLanguage(null);
      const liveTable: Record<string, Record<string, string>> = {
        en: { greeting: "Hello" },
      };
      const initial = createStrings(liveTable);
      expect(initial.language).toBe("en");
      expect(win.document.documentElement.lang).toBe("en");
      expect(win.document.documentElement.dir).toBe("ltr");

      // Simulate locales/ar.js populating window.__cmuxStrings["ar"] before languagechange.
      liveTable.ar = { greeting: "مرحبا" };
      await setAppLanguage("ar");
      expect(win.document.documentElement.lang).toBe("ar");
      expect(win.document.documentElement.dir).toBe("rtl");
    } finally {
      await setAppLanguage(null);
      globalThis.document = prevDoc;
      globalThis.window = prevWin;
      await win.close();
    }
  });

  test("renderLocalized rebuilds rendered text when a locale pack arrives after mount", async () => {
    const win = new HappyWindow();
    const prevDoc = globalThis.document;
    const prevWin = globalThis.window;
    globalThis.document = win.document as unknown as Document;
    globalThis.window = win as unknown as Window & typeof globalThis;
    const rendered: ReactNode[] = [];
    const fakeRoot: Root = {
      render(node: ReactNode) {
        rendered.push(node);
      },
      unmount() {},
    };
    try {
      await setAppLanguage(null);
      const liveTable: Record<string, Record<string, string>> = {
        en: { heading: "Pull Request", title: "GitHub" },
      };
      renderLocalized(
        fakeRoot,
        liveTable,
        (strings) => strings.t("heading"),
        (strings) => strings.t("title"),
      );
      expect(rendered).toEqual(["Pull Request"]);
      expect(win.document.title).toBe("GitHub");

      // Language pack downloads after mount, populates the live table, and notifies the page.
      liveTable.de = { heading: "Pull-Request", title: "GitHub DE" };
      await setAppLanguage("de");
      expect(rendered).toEqual(["Pull Request", "Pull-Request"]);
      expect(win.document.title).toBe("GitHub DE");
      expect(win.document.documentElement.lang).toBe("de");
    } finally {
      await setAppLanguage(null);
      globalThis.document = prevDoc;
      globalThis.window = prevWin;
      await win.close();
    }
  });

  test("PickerStore.setLanguage refreshes cached emoji labels and category titles", () => {
    let lang = "en";
    const store = new PickerStore({
      emoji: {
        records: [
          new EmojiRecord(0, "😀", "smileys-emotion", 10, { en: "grinning face", ja: "にっこり笑顔" }, "smile", [
            "grinning",
          ]),
        ],
        unicode: { emoji: "15.1", cldr: "45" },
        groups: ["smileys-emotion"],
      },
      language: lang,
      titles: (id) => `${lang}:${id}`,
    });
    expect(store.getSnapshot().categories[0]?.label).toBe("en:all");
    expect(store.getSnapshot().layout.items[0]?.label).toBe("grinning face");

    lang = "ja";
    store.setLanguage("ja");
    expect(store.getSnapshot().categories[0]?.label).toBe("ja:all");
    expect(store.getSnapshot().layout.items[0]?.label).toBe("にっこり笑顔");
  });

  test("build-pages-web.sh SPLIT_STRINGS and SPLIT_PANE_STRINGS are subsets of PAGES", () => {
    const script = readFileSync(path.resolve(import.meta.dir, "../../scripts/cmux-next/build-pages-web.sh"), "utf8");
    const pagesBlock = script.match(/^PAGES="\n([\s\S]*?)\n"/m)?.[1] ?? "";
    const extraPages = [...script.matchAll(/^PAGES="\$PAGES ([^"]+)"/gm)].flatMap((m) => m[1].split(/\s+/));
    const pages = new Set([...pagesBlock.trim().split(/\s+/), ...extraPages]);
    const splitStrings = (script.match(/^SPLIT_STRINGS="([^"]+)"/m)?.[1] ?? "").split(/\s+/).filter(Boolean);
    const splitPaneStrings = (script.match(/^SPLIT_PANE_STRINGS="([^"]+)"/m)?.[1] ?? "").split(/\s+/).filter(Boolean);

    expect(splitStrings.length).toBeGreaterThan(20);
    expect(splitPaneStrings.length).toBe(3);
    for (const page of splitStrings) expect(pages.has(page)).toBe(true);
    for (const page of splitPaneStrings) expect(pages.has(page)).toBe(true);
  });
});
