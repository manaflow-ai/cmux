// l10n-allow-file: unit test fixtures for runtime perf wave #2ba.
import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { transcriptBlocks } from "../src/agent-session/acpmux/backgroundTasks/subagentTranscriptModel";
import { clearPushedDrops, pushedPastePaths, receivePushedDrop } from "../src/agent-session/acpmux/composer/dropPush";
import { FindReveal } from "../src/agent-session/acpmux/conversation/chatFind";
import { EditDiffFrame } from "../src/agent-session/acpmux/conversation/EditDiff";
import type { DiffLine, TurnFile } from "../src/agent-session/acpmux/diff";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { mergeLeavingRows, useRowPresence } from "../src/agent-session/acpmux/rowPresence";
import { routedIssue, routedIssues, routedPullRequest } from "../src/pages/github/types";
import homeStrings from "../src/pages/home-channels/generated/strings.json";
import { Palette, type PaletteItem } from "../src/pages/home-channels/Palette";
import { resolveImageURL } from "../src/pages/markdown/host";
import {
  areaResetGroup,
  nextDurableUndo,
  nextLookUndo,
  parseDurableHistory,
  rowGroupId,
} from "../src/pages/settings/durableHistory";
import { schema } from "../src/pages/settings/schema";
import {
  dynamicChoices,
  memoryValue,
  nextWhen,
  renameWhen,
  type PictureChoice,
} from "../src/pages/settings/wallpaperSwitch";
import {
  contrastBetween,
  mixColors,
  syntaxPaletteColor,
  withMinimumContrast,
  withMinimumContrastOn,
} from "../src/syntax-colors";
import { teardownDom } from "./support/domTeardown";

const hex = (digits: string) => `#${digits}`;

function referenceMergeLeavingRows(previous: readonly string[], next: readonly string[]): string[] {
  const kept = new Set(next);
  const merged = [...next];
  previous.forEach((value, index) => {
    if (kept.has(value)) return;
    let at = 0;
    for (let before = index - 1; before >= 0; before -= 1) {
      const found = merged.indexOf(previous[before]!);
      if (found >= 0) {
        at = found + 1;
        break;
      }
    }
    merged.splice(at, 0, value);
  });
  return merged;
}

function makeDom() {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
    virtualConsole: new VirtualConsole(),
  });
  const scope = globalThis as Record<string, unknown>;
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    PointerEvent: dom.window.MouseEvent,
    MutationObserver: dom.window.MutationObserver,
    NodeFilter: dom.window.NodeFilter,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    localStorage: dom.window.localStorage,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  const saved: Array<[string, boolean, unknown]> = [];
  for (const key of Object.keys(replacements)) {
    saved.push([key, key in scope, scope[key]]);
    scope[key] = replacements[key];
  }
  const container = dom.window.document.getElementById("root")!;
  return { dom, scope, saved, container, root: createRoot(container) };
}

let activeDom: ReturnType<typeof makeDom> | undefined;

afterEach(async () => {
  clearPushedDrops();
  if (!activeDom) return;
  const { dom, scope, saved, root } = activeDom;
  activeDom = undefined;
  await act(async () => {
    root.unmount();
  });
  await teardownDom(saved, { window: dom.window, scope });
});

describe("rowPresence O(N) mergeLeavingRows and useRowPresence", () => {
  test("matches reference oracle across unique, reordered, and duplicate sequences", () => {
    let seed = 0x5eed1234;
    const rand = () => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed;
    };
    const universe = ["a", "b", "c", "d", "e", "f", "g", "h"];
    for (let trial = 0; trial < 200; trial += 1) {
      const allowDup = trial >= 120;
      const pick = (len: number) => {
        const out: string[] = [];
        const pool = [...universe];
        for (let i = 0; i < len; i += 1) {
          if (allowDup) out.push(universe[rand() % universe.length]!);
          else if (pool.length > 0) out.push(pool.splice(rand() % pool.length, 1)[0]!);
        }
        return out;
      };
      const previous = pick(rand() % 10);
      const next = pick(rand() % 10);
      expect(mergeLeavingRows(previous, next)).toEqual(referenceMergeLeavingRows(previous, next));
    }
  });

  test("useRowPresence tracks enter, leave, and swap transitions while open", async () => {
    activeDom = makeDom();
    activeDom.dom.window.matchMedia = (() => ({
      matches: false,
      media: "",
      onchange: null,
      addEventListener() {},
      removeEventListener() {},
      addListener() {},
      removeListener() {},
      dispatchEvent: () => false,
    })) as unknown as typeof window.matchMedia;
    let snapshot: { rows: readonly string[]; motions: Record<string, string | undefined> } = {
      rows: [],
      motions: {},
    };
    function Probe({ rows, labels }: { rows: readonly string[]; labels: Record<string, string> }) {
      const presence = useRowPresence(rows, true, "list", (id) => labels[id] ?? "");
      const motions: Record<string, string | undefined> = {};
      for (const id of presence.rows) motions[id] = presence.motion(id);
      snapshot = { rows: presence.rows, motions };
      return null;
    }
    const { root } = activeDom;
    await act(async () => {
      root.render(<Probe rows={["a", "b", "c"]} labels={{ a: "A", b: "B", c: "C" }} />);
    });
    expect(snapshot.rows).toEqual(["a", "b", "c"]);
    await act(async () => {
      root.render(<Probe rows={["a", "c", "d"]} labels={{ a: "A", c: "C2", d: "D" }} />);
    });
    expect(snapshot.rows).toEqual(["a", "b", "c", "d"]);
    expect(snapshot.motions).toEqual({ a: undefined, b: "leave", c: "swap", d: "enter" });
  });
});

describe("syntax-colors exact hex and contrast parity", () => {
  test("parses 3/6/8-digit hex and matches contrast/mix invariants", () => {
    const black = hex("000000");
    const white = hex("ffffff");
    expect(contrastBetween(black, white)).toBeCloseTo(21, 10);
    expect(contrastBetween(black, hex("fff"))).toBeCloseTo(21, 10);
    expect(contrastBetween(black, hex("ffffff80"))).toBeCloseTo(21, 10);
    expect(contrastBetween("not-a-color", white)).toBeNull();
    expect(mixColors(hex("000"), hex("fff"), 0.5)).toBe(hex("808080"));
    expect(mixColors(" invalid ", white, 0.5)).toBe("invalid");

    const lifted = withMinimumContrast(hex("222222"), black, white, 4.5);
    expect(contrastBetween(lifted, black)!).toBeGreaterThanOrEqual(4.5);

    const liftedMulti = withMinimumContrastOn(hex("444444"), [black, hex("181818")], white, 3);
    expect(contrastBetween(liftedMulti, black)!).toBeGreaterThanOrEqual(3);
    expect(contrastBetween(liftedMulti, hex("181818"))!).toBeGreaterThanOrEqual(3);

    const picked = syntaxPaletteColor({ "1": hex("336699") }, [99, 1], "dark", black, white, 3);
    expect(contrastBetween(picked, black)!).toBeGreaterThanOrEqual(3);

    const fallback = syntaxPaletteColor({}, [2], "dark", [black, hex("101010")], white, 3);
    expect(fallback.startsWith("#")).toBe(true);
    expect(contrastBetween(fallback, hex("101010"))!).toBeGreaterThanOrEqual(3);
  });
});

describe("dropPush LIFO matching and trailing-slash basename", () => {
  test("matches newest pushed local drop first and strips trailing slashes", async () => {
    receivePushedDrop({ local: true, items: [{ path: "/tmp/old/Archive///", folder: false }] });
    receivePushedDrop({ local: true, items: [{ path: "/tmp/new/Archive///", folder: false }] });
    const zipFile = new File(["bytes"], "Archive.zip");
    const result = await pushedPastePaths([zipFile], async () => undefined);
    expect(result).toEqual([{ path: "/tmp/new/Archive///", folder: true }]);
  });
});

describe("EditDiffFrame lazy FindReveal text folding", () => {
  test("skips find text materialization while Find is closed and opens preview on needle hit", async () => {
    activeDom = makeDom();
    let lineTextReads = 0;
    const makeLine = (text: string, newLine: number): DiffLine => ({
      type: "add",
      newLine,
      get text() {
        lineTextReads += 1;
        return text;
      },
    });
    const file: TurnFile = {
      path: "src/components/Widget.ts",
      displayPath: "src/components/Widget.ts",
      created: false,
      additions: 12,
      deletions: 0,
      edits: [
        {
          toolId: "tool-1",
          numbered: true,
          hunks: [
            {
              lines: Array.from({ length: 12 }, (_, i) =>
                makeLine(i === 10 ? "specialNeedleToken" : `line ${i}`, i + 1),
              ),
            },
          ],
        },
      ],
    };
    const StubHunks = () => <div className="stub-hunks" />;
    const { root, container } = activeDom;

    await act(async () => {
      root.render(
        <FindReveal.Provider value={undefined}>
          <EditDiffFrame file={file} hunks={StubHunks} />
        </FindReveal.Provider>,
      );
    });
    const readsWhileClosed = lineTextReads;
    expect(container.querySelector(".cv-edit-diff__name")?.textContent).toBe("Widget.ts");
    expect(container.querySelector(".cv-edit-diff__body")?.getAttribute("data-preview")).toBe("cut");

    let repaints = 0;
    await act(async () => {
      root.render(
        <FindReveal.Provider
          value={{
            rowId: "r1",
            card: false,
            needle: "specialneedletoken",
            repaint: () => {
              repaints += 1;
            },
          }}
        >
          <EditDiffFrame file={file} hunks={StubHunks} />
        </FindReveal.Provider>,
      );
    });
    expect(lineTextReads).toBeGreaterThan(readsWhileClosed);
    expect(repaints).toBeGreaterThanOrEqual(1);
    expect(container.querySelector(".cv-edit-diff__body")?.getAttribute("data-preview")).toBe("all");
  });
});

describe("durableHistory, subagentTranscriptModel, wallpaperSwitch, markdown/host, github/types, Palette", () => {
  test("durableHistory parses entries, skips undone & bookkeeping revisions, and computes group ids", () => {
    const entries = parseDurableHistory({
      entries: [
        { revision: "5", at: 500, origin: "app", keys: ["appearance.backgroundMemory"], undoes: null },
        { revision: 4, at: 400, origin: "app", keys: ["theme"], undoes: 3 },
        { revision: 3, at: 300, origin: "user", keys: ["theme"], undoes: null },
        { revision: 2, at: 200, origin: "user", keys: ["font.size"], undoes: null },
        { revision: "bad", at: 100, origin: "user", keys: [] },
      ],
    });
    expect(entries.length).toBe(4);
    expect(nextDurableUndo(entries)?.revision).toBe(5);
    expect(nextLookUndo(entries)?.revision).toBe(2);

    const firstRow = schema.rows[0]!;
    const groupId = rowGroupId(firstRow);
    const sameGroupKeys = schema.rows.filter((row) => rowGroupId(row) === groupId).map((row) => row.key);
    expect(areaResetGroup({ keys: sameGroupKeys })).toBe(groupId);
    expect(areaResetGroup({ keys: ["nonexistent.key"] })).toBeNull();
  });

  test("subagentTranscriptModel folds stretches in a single pass with exact call/failed/running counts", () => {
    const rows = [
      {
        id: "w1",
        kind: "assistant",
        text: "",
        items: [
          { kind: "tool", id: "t1", tool: { id: "t1", title: "Read", status: "failed", category: "read", input: {} } },
        ],
      },
      {
        id: "w2",
        kind: "assistant",
        text: "",
        items: [
          {
            kind: "tool",
            id: "t2",
            tool: { id: "t2", title: "Run", status: "in_progress", category: "shell", input: {} },
          },
        ],
      },
      { id: "r1", kind: "assistant", text: "Done" },
    ] as unknown as AcpmuxRow[];
    const blocks = transcriptBlocks(rows, 2);
    expect(blocks.length).toBe(2);
    const run = blocks[0]!;
    expect(run.type).toBe("run");
    if (run.type === "run") {
      expect(run.calls).toBe(2);
      expect(run.failed).toBe(1);
      expect(run.running).toBe(true);
      expect(run.items.length).toBe(2);
    }
  });

  test("wallpaperSwitch orders downloaded dynamic choices first and updates schedules cleanly", () => {
    const choices: PictureChoice[] = [
      { id: "system:a.heic", title: "A", downloaded: false },
      { id: "system:b.madesktop", title: "B", downloaded: true },
      { id: "system:c.heic", title: "C", video: true },
      { id: "system:d.heic", title: "D", dynamic: false },
      { id: "painting:e", title: "E", dynamic: true },
      { id: "system:f.jpg", title: "F", dynamic: true },
    ];
    expect(dynamicChoices(choices).map((c) => c.id)).toEqual(["system:b.madesktop", "system:f.jpg", "system:a.heic"]);
    expect(memoryValue({ rotate: "daily", folder: null, off: "desktop" })).toEqual({ rotate: "daily", off: "desktop" });
    expect(nextWhen({ sunrise: "a", sunset: "b" })).toBe("noon");
    expect(renameWhen({ sunrise: "a", sunset: "b" }, "sunrise", "dawn")).toEqual({ dawn: "a", sunset: "b" });
    expect(renameWhen({ sunrise: "a", sunset: "b" }, "sunrise", "sunset")).toBeNull();
  });

  test("markdown resolveImageURL and github route parsers preserve strict validation", () => {
    expect(resolveImageURL("./dir/my image.png?v=1#top", "asset://base/")).toBe("asset://base/dir/my%20image.png");
    expect(resolveImageURL("../secret.png", "asset://base/")).toBe("");
    expect(resolveImageURL("dir/../secret.png", "asset://base/")).toBe("");
    expect(resolveImageURL("data:image/png;base64,AAAA", undefined)).toBe("data:image/png;base64,AAAA");
    expect(resolveImageURL("https://example.com/a.png", "asset://base/", undefined)).toBe("");

    expect(routedPullRequest("#/pull?url=https%3A%2F%2Fgithub.com%2Fmanaflow-ai%2Fcmux%2Fpull%2F42")).toEqual({
      url: "https://github.com/manaflow-ai/cmux/pull/42",
      repo: "manaflow-ai/cmux",
      number: 42,
    });
    expect(routedIssues("#/issues?repo=manaflow-ai%2Fcmux")).toEqual({ repo: "manaflow-ai/cmux" });
    expect(routedIssues("#/issues?repo=..%2Fcmux")).toBeUndefined();
    expect(routedIssues("#/issues?repo=cmux%2F.")).toBeUndefined();
    expect(routedIssue("#/issue?url=https%3A%2F%2Fgithub.com%2Fmanaflow-ai%2Fcmux%2Fissues%2F7")).toEqual({
      url: "https://github.com/manaflow-ai/cmux/issues/7",
      repo: "manaflow-ai/cmux",
      number: 7,
    });
  });

  test("home-channels Palette renders grouped items in fixed section order with single-pass headings", async () => {
    activeDom = makeDom();
    const { root, dom } = activeDom;
    const ran: string[] = [];
    const items: PaletteItem[] = [
      { id: "act-1", group: "actions", title: "New Channel", run: () => ran.push("act-1") },
      { id: "conv-1", group: "conversations", title: "General", run: () => ran.push("conv-1") },
      { id: "thr-1", group: "threads", title: "Deploy thread", run: () => ran.push("thr-1") },
      { id: "conv-2", group: "conversations", title: "Random", run: () => ran.push("conv-2") },
    ];
    const table = homeStrings.en as Record<string, string>;
    const strings = { t: (key: string) => table[key] ?? key, locale: "en" };
    await act(async () => {
      root.render(
        <Palette
          items={items}
          rank={async () => ({
            sections: [
              {
                sectionIndex: 0,
                rows: [0, 1, 2, 3].map((index) => ({ index, score: 1, highlights: [] })),
              },
            ],
          })}
          strings={strings as never}
          onClose={() => {}}
        />,
      );
    });
    const titles = Array.from(dom.window.document.querySelectorAll(".lg-palette-title")).map((el) => el.textContent);
    expect(titles).toEqual(["General", "Random", "Deploy thread", "New Channel"]);
    expect(dom.window.document.querySelectorAll(".lg-palette-heading").length).toBe(3);
  });
});
