import { describe, expect, test } from "bun:test";
import { insertSortedUnique } from "../src/ui/virtualRange";
import {
  LOOK_BUNDLES,
  WALK_PATHS,
  bundleWrites,
  chatFeel,
  chatFeelWrites,
  computerUse,
  computerUseWrites,
  finishSoundOn,
  finishSoundWrites,
  noise,
  noiseWrites,
  permission,
  permissionWrites,
  pickedBundle,
  restoreWrites,
  tidyOn,
  tidyWrites,
  walkValues,
  type WalkValues,
} from "../src/pages/onboarding/walk";
import {
  checkedBrowsers,
  countsLine,
  keyIntent,
  primaryLabels,
  quotationMarks,
  quotedList,
} from "../src/pages/onboarding/text";
import { loginList, tokens } from "../src/pages/passwords/model";
import { MAX_IMPORT_GROUPS, parseOneTab, workspaceTabs } from "../src/pages/stash/model";
import { formatDay, formatDays, formatDuration, formatHour, formatWait, stripLabel } from "../src/pages/stats/shape";
import { FilesStore } from "../src/pages/files/store";
import { FilesOps } from "../src/pages/files/types";
import { TerminalHistoryStore } from "../src/pages/terminal-history/store";
import { TERMINAL_HISTORY_PAGE, type TranscriptPage } from "../src/pages/terminal-history/types";
import type { Strings } from "../src/pages/shared/i18n";
import type { MakeItYoursState } from "../src/pages/onboarding/ops";

const mockStrings: Strings = {
  language: "en-US",
  t: (key: string) => key,
  format: (key: string, ...args: string[]) => `${key}(${args.join(",")})`,
};

describe("Wave 99 — insertSortedUnique virtual range helper", () => {
  test("inserts at start, middle, end, ignores duplicates, negatives, and out-of-range", () => {
    const indexes: number[] = [];
    insertSortedUnique(indexes, 5, 10);
    insertSortedUnique(indexes, 2, 10);
    insertSortedUnique(indexes, 8, 10);
    insertSortedUnique(indexes, 5, 10);
    insertSortedUnique(indexes, 0, 10);
    insertSortedUnique(indexes, 10, 10);
    insertSortedUnique(indexes, -1, 10);
    insertSortedUnique(indexes, 11, 10);
    expect(indexes).toEqual([0, 2, 5, 8, 10]);

    const contiguous = [10, 11, 12, 13];
    insertSortedUnique(contiguous, 12);
    insertSortedUnique(contiguous, 3);
    insertSortedUnique(contiguous, 25);
    insertSortedUnique(contiguous, 3);
    expect(contiguous).toEqual([3, 10, 11, 12, 13, 25]);
  });
});

describe("Wave 99 — onboarding walk.ts zero-alloc diffs and short-circuit bundle match", () => {
  const baseChoices: MakeItYoursState = {
    workStyle: "gui",
    density: "cozy",
    background: null,
    opacity: 0.85,
    opacitySet: false,
    material: null,
    densities: [{ id: "cozy", name: "Cozy" }],
    backgrounds: [],
    materials: [],
    loaded: true,
    walk: {},
  };

  test("walkValues, bundleWrites, pickedBundle, and restoreWrites round-trip cleanly", () => {
    const opened = walkValues(baseChoices);
    expect(pickedBundle(opened, opened)).toBe("house");

    const studio = LOOK_BUNDLES.find((b) => b.id === "studio")!;
    const writes = bundleWrites(studio, opened, opened);
    expect(writes.length).toBeGreaterThan(0);

    const applied: WalkValues = { ...opened };
    for (const w of writes) applied[w.path] = w.value;
    expect(pickedBundle(opened, applied)).toBe("studio");
    expect(bundleWrites(studio, opened, applied)).toEqual([]);

    // Restore back to opened
    const restored = restoreWrites(opened, applied);
    expect(restored.workStyle).toBeNull();
    expect(restored.writes.length).toBe(writes.length);
    for (const w of restored.writes) applied[w.path] = w.value;
    expect(pickedBundle(opened, applied)).toBe("house");
  });

  test("tidy, permission, computerUse, finishSound, noise, and chatFeel writes avoid no-op writes", () => {
    const opened = walkValues(baseChoices);
    expect(tidyOn(opened)).toBe(false);
    const onWrites = tidyWrites(true, opened, opened);
    expect(onWrites.length).toBe(3);
    const tidied: WalkValues = { ...opened };
    for (const w of onWrites) tidied[w.path] = w.value;
    expect(tidyOn(tidied)).toBe(true);
    expect(tidyWrites(true, opened, tidied)).toEqual([]);
    expect(tidyWrites(false, opened, tidied).length).toBe(3);

    expect(permission(opened)).toBe("fullAccess");
    expect(permissionWrites("fullAccess", opened, opened)).toEqual([]);
    expect(permissionWrites("ask", opened, opened)).toEqual([{ path: WALK_PATHS.permission, value: "ask" }]);

    expect(computerUse(opened)).toBe("fullAccess");
    expect(computerUseWrites("fullAccess", opened, opened)).toEqual([]);
    expect(computerUseWrites("lookOnly", opened, opened)).toEqual([
      { path: WALK_PATHS.computerUse, value: "lookOnly" },
    ]);

    expect(finishSoundOn(opened)).toBe(false);
    expect(finishSoundWrites(false, opened, opened)).toEqual([]);
    expect(finishSoundWrites(true, opened, opened)).toEqual([{ path: WALK_PATHS.finishSound, value: true }]);

    expect(noise(opened)).toBe("bannersSound");
    expect(noiseWrites("bannersSound", opened, opened)).toEqual([]);
    expect(noiseWrites("quiet", opened, opened)).toEqual([
      { path: WALK_PATHS.desktop, value: "never" },
      { path: WALK_PATHS.sound, value: "none" },
    ]);

    expect(chatFeel(opened)).toBe("instant");
    expect(chatFeelWrites("instant", opened, opened)).toEqual([]);
    expect(chatFeelWrites("top", opened, opened)).toEqual([{ path: WALK_PATHS.sendScrollsToTop, value: true }]);
  });
});

describe("Wave 99 — onboarding text.ts single-pass helpers & Set keyIntent lookup", () => {
  test("countsLine, checkedBrowsers, quotationMarks, quotedList, primaryLabels, keyIntent", () => {
    expect(
      countsLine(mockStrings, {
        bookmarks: 12,
        history: 0,
        openTabs: 3,
        extensions: 0,
        cookies: 0,
        passwords: 5,
        searchEngines: 1,
      }),
    ).toBe(
      "onboarding.kind.bookmarks 12 · onboarding.kind.openTabs 3 · onboarding.kind.passwords 5 · onboarding.kind.searchEngine",
    );

    expect(
      checkedBrowsers({
        rows: [
          { kind: "profile", browserName: "Chrome", checked: true },
          { kind: "awaiting", browserName: "Safari", checked: true },
          { kind: "profile", browserName: "Chrome", checked: true },
          { kind: "profile", browserName: "Arc", checked: false },
          { kind: "profile", browserName: "Safari", checked: true, needsFullDiskAccess: true },
          { kind: "profile", browserName: "Firefox", checked: true },
        ],
      }),
    ).toEqual([
      { name: "Chrome", count: 2 },
      { name: "Firefox", count: 1 },
    ]);

    expect(quotationMarks("fr-CA")).toEqual(["«", "»"]);
    expect(quotationMarks("zh-Hant")).toEqual(["「", "」"]);
    expect(quotationMarks("en-US")).toEqual(["“", "”"]);
    expect(quotedList(["A", "B"], "en-US")).toContain("“A”");
    expect(primaryLabels(mockStrings, "importData").length).toBe(6);
    expect(primaryLabels(mockStrings, "agents").length).toBe(1);

    const footer = {
      primary: "continue" as const,
      primaryEnabled: true,
      skip: "skip" as const,
      showsBack: false,
      backEnabled: false,
      progress: null,
    };
    const checkboxTarget = { tagName: "INPUT", type: "checkbox", closest: () => null };
    const textTarget = { tagName: "INPUT", type: "email", closest: () => null };
    expect(keyIntent({ key: "Enter", target: checkboxTarget }, footer)).toBe("next");
    expect(keyIntent({ key: "Enter", target: textTarget }, footer)).toBeNull();
  });
});

describe("Wave 99 — passwords model, stash model, and stats shape", () => {
  test("tokens trims and folds without empty elements; loginList preserves positions and last flags", () => {
    expect(tokens("   ")).toEqual([]);
    expect(tokens("  GitHub   \t  admin  ")).toEqual(["github", "admin"]);
    const windowed = loginList([
      {
        site: "example.com",
        rows: [
          {
            id: "1",
            site: "example.com",
            username: "a",
            url: "https://example.com",
            created: 1,
            last_used: 2,
            times_used: 1,
            weak: false,
            reused: false,
          },
          {
            id: "2",
            site: "example.com",
            username: "b",
            url: "https://example.com",
            created: 1,
            last_used: 3,
            times_used: 2,
            weak: false,
            reused: false,
          },
        ],
      },
    ]);
    expect(windowed.rows).toBe(2);
    expect(windowed.items[1]).toMatchObject({ kind: "login", last: false, position: 1 });
    expect(windowed.items[2]).toMatchObject({ kind: "login", last: true, position: 2 });
  });

  test("workspaceTabs and parseOneTab handle mixed line endings and group cap", () => {
    expect(workspaceTabs({ id: "p1", kind: "tab", url: "https://a.test" })).toEqual([]);
    expect(
      workspaceTabs({
        id: "w1",
        kind: "workspace",
        tabs: [{ title: "Docs", url: "https://a.test" }, { url: "https://b.test" }, {}],
      }),
    ).toEqual(["Docs", "https://b.test"]);

    const parsed = parseOneTab("https://a.test | A\r\nhttps://b.test | B\r\n\r\nhttps://c.test\rhttps://d.test");
    expect(parsed).toEqual([
      {
        tabs: [
          { url: "https://a.test", title: "A" },
          { url: "https://b.test", title: "B" },
        ],
      },
      { tabs: [{ url: "https://c.test" }, { url: "https://d.test" }] },
    ]);

    const manyGroups = Array.from({ length: MAX_IMPORT_GROUPS + 25 }, (_, i) => `https://g${i}.test`).join("\n\n");
    expect(parseOneTab(manyGroups).length).toBe(MAX_IMPORT_GROUPS);
  });

  test("stats shape formatters produce identical output via hoisted Intl options and Date.UTC", () => {
    expect(formatDuration(0, "en-US")).toBe("0m");
    expect(formatDuration(125 * 60_000, "en-US")).toBe("2h 5m");
    expect(formatWait(45_000, "en-US")).toBe("45s");
    expect(formatWait(125_000, "en-US")).toBe("2m 5s");
    expect(formatDays(3, "en-US")).toBe("3 days");
    expect(formatDay("2026-10-12", "en-US")).toBe("Mon, Oct 12");
    expect(stripLabel("2026-10-12", 1, 30, "en-US")).toBe("");
    expect(stripLabel("2026-10-12", 0, 30, "en-US")).toBe("12");
    expect(stripLabel("2026-10-12", 0, 7, "en-US")).toBe("Mon");
    expect(formatHour(13, "en-US")).toBe("1 PM");
  });
});

describe("Wave 99 — FilesStore and TerminalHistoryStore single-pass state operations", () => {
  test("FilesStore preserves rows reference on setDraft and expands nested ancestors without split arrays", async () => {
    const listed: string[] = [];
    const client = {
      call: async (op: string, params: Record<string, unknown>) => {
        if (op === FilesOps.root) return { folder: "/repo", name: "repo" };
        if (op === FilesOps.list) {
          const p = String(params.path ?? "");
          listed.push(p);
          if (p === "") {
            return {
              entries: [
                { name: ".hidden", kind: "directory" },
                { name: "src", kind: "directory" },
                { name: "README.md", kind: "file" },
              ],
            };
          }
          if (p === "src") return { entries: [{ name: "nested", kind: "directory" }] };
          return { entries: [] };
        }
        if (op === FilesOps.read) {
          return {
            path: String(params.path),
            name: "index.ts",
            text: "hello",
            hash: "h1",
            size: 5,
            binary: false,
            readOnly: false,
          };
        }
        return {};
      },
      subscribe: async () => () => {},
    };

    const store = new FilesStore(client as never);
    await store.start();
    store.prefetchForSearch();
    // Visible dir `src` must be requested before dotfile `.hidden`.
    expect(listed.indexOf("src")).toBeGreaterThan(-1);
    expect(listed.indexOf(".hidden")).toBeGreaterThan(listed.indexOf("src"));

    store.openFile("/src//nested/index.ts");
    await Promise.resolve();
    await Promise.resolve();
    const snap1 = store.getSnapshot();
    expect(snap1.expanded.has("src")).toBe(true);
    expect(snap1.expanded.has("src/nested")).toBe(true);
    expect(snap1.expanded.has("src/nested/index.ts")).toBe(false);

    const rowsBefore = snap1.rows;
    store.setDraft("hello world");
    expect(store.getSnapshot().rows).toBe(rowsBefore);
  });

  test("TerminalHistoryStore orders before/after rawRanges and enforces MAX_VISIBLE_TURNS cap", async () => {
    let callNum = 0;
    const provider = {
      call: async (op: string) => {
        if (op !== TERMINAL_HISTORY_PAGE) throw new Error("unexpected op");
        callNum += 1;
        if (callNum === 1) {
          const page: TranscriptPage = {
            key: "k1",
            title: "Session",
            createdMs: 1,
            updatedMs: 2,
            pageEnd: 200,
            before: 100,
            turns: Array.from({ length: 200 }, (_, i) => ({
              prompt: `p${i}`,
              answer: `a${i}`,
              tools: [],
            })),
            rawRanges: [
              { start: 10, end: 20, position: "after" },
              { start: 1, end: 5, position: "before" },
            ],
          };
          return page;
        }
        const older: TranscriptPage = {
          key: "k1",
          title: "Session",
          createdMs: 1,
          updatedMs: 2,
          pageEnd: 100,
          before: null,
          turns: Array.from({ length: 200 }, (_, i) => ({
            prompt: `old${i}`,
            answer: `olda${i}`,
            tools: [],
          })),
        };
        return older;
      },
    };

    const store = new TerminalHistoryStore(provider as never, "k1");
    await store.load();
    const firstSnap = store.getSnapshot();
    expect(firstSnap.turns.length).toBe(202);
    expect(firstSnap.turns[0]!.raw?.position).toBe("before");
    expect(firstSnap.turns[201]!.raw?.position).toBe("after");

    await store.loadOlder();
    const secondSnap = store.getSnapshot();
    expect(secondSnap.turns.length).toBe(360);
    expect(secondSnap.hasNewer).toBe(true);
    expect(secondSnap.turns[0]!.prompt).toBe("old0");
  });
});
