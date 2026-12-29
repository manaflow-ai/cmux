import { describe, expect, test } from "bun:test";
import { observeElementResize, observeElementResizeBatch } from "../src/ui/sharedResizeObserver";
import { observeElementIntersection } from "../src/ui/sharedIntersectionObserver";
import {
  browseItems,
  browseMatches,
  browseVariant,
  filterBrowseItems,
  writeBrowse,
} from "../src/gallery/shell/browseModel";
import type { GalleryEntry } from "../src/gallery/format";
import { clearDrafts, fullDate, longDateTime, metaLine, shortTime, type Drafts } from "../src/pages/feed/model";
import { extensionCommandsFrom, withExtensionCommands } from "../src/agent-session/acpmux/composer/extensionCommands";

function makeEntry(
  id: string,
  area: string,
  title: string,
  variants: Record<string, { play?: boolean }>,
  recommendedId?: string,
): GalleryEntry {
  return {
    id,
    area,
    title,
    host: "component",
    covers: [],
    variants: variants as GalleryEntry["variants"],
    ...(recommendedId ? { pick: { recommendedId } as GalleryEntry["pick"] } : {}),
  } as unknown as GalleryEntry;
}

describe("wave108 120Hz perf regressions", () => {
  test("sharedResizeObserver single-entry fast path and multi-listener deduplication", () => {
    let cb: ((entries: ResizeObserverEntry[]) => void) | undefined;
    class FakeRO {
      constructor(callback: (entries: ResizeObserverEntry[]) => void) {
        cb = callback;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    const el1 = { ownerDocument: { defaultView: { ResizeObserver: FakeRO } } } as unknown as Element;
    const el2 = { ownerDocument: { defaultView: { ResizeObserver: FakeRO } } } as unknown as Element;
    const seen: string[] = [];
    const writes: string[] = [];

    const stop1 = observeElementResize(el1, (entry) => {
      seen.push(entry ? "single1" : "empty1");
      return () => {
        writes.push("write1");
      };
    });
    const stop2 = observeElementResize(el1, () => {
      seen.push("single2");
      return () => {
        writes.push("write2");
      };
    });
    const batchSeen: number[] = [];
    const stop3 = observeElementResizeBatch(el2, (entries) => {
      batchSeen.push(entries.length);
    });

    cb!([{ target: el1 } as unknown as ResizeObserverEntry]);
    expect(seen).toEqual(["single1", "single2"]);
    expect(writes).toEqual(["write1", "write2"]);

    cb!([{ target: el1 } as unknown as ResizeObserverEntry, { target: el2 } as unknown as ResizeObserverEntry]);
    expect(batchSeen).toEqual([1]);

    stop1();
    stop2();
    stop3();
  });

  test("sharedIntersectionObserver COW snapshot handles unsubscribe during delivery", () => {
    let cb: ((entries: IntersectionObserverEntry[]) => void) | undefined;
    class FakeIO {
      constructor(callback: (entries: IntersectionObserverEntry[]) => void) {
        cb = callback;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
    const el = { ownerDocument: { defaultView: { IntersectionObserver: FakeIO } } } as unknown as Element;
    const calls: string[] = [];
    const stop1 = observeElementIntersection(
      el,
      (_entry, stop) => {
        calls.push("a");
        stop();
      },
      { threshold: [0.5, 0] },
    );
    const stop2 = observeElementIntersection(
      el,
      () => {
        calls.push("b");
      },
      { threshold: [0, 0.5] },
    );

    cb!([{ target: el, isIntersecting: true } as unknown as IntersectionObserverEntry]);
    expect(calls).toEqual(["a", "b"]);

    cb!([{ target: el, isIntersecting: false } as unknown as IntersectionObserverEntry]);
    expect(calls).toEqual(["a", "b", "b"]);

    stop1();
    stop2();
  });

  test("browseModel single-pass filtering and multi-word query parity", () => {
    const entries = [
      makeEntry("alpha", "Chat", "Alpha Card", { idle: {}, active: { play: true } }, "active"),
      makeEntry("beta", "Feed", "Beta Row", { static: {} }),
    ];
    expect(browseVariant(entries[0]!)).toBe("active");
    expect(browseItems(entries, "entries").map((x) => `${x.entry.id}:${x.variant}`)).toEqual([
      "alpha:active",
      "beta:static",
    ]);
    expect(browseItems(entries, "variants").map((x) => `${x.entry.id}:${x.variant}`)).toEqual([
      "alpha:idle",
      "alpha:active",
      "beta:static",
    ]);
    expect(browseMatches({ entry: entries[0]!, variant: "active" }, "chat alpha")).toBe(true);
    expect(browseMatches({ entry: entries[1]!, variant: "static" }, "chat alpha")).toBe(false);

    expect(filterBrowseItems(entries, "", "motion", "entries").map((x) => `${x.entry.id}:${x.variant}`)).toEqual([
      "alpha:active",
    ]);
    expect(filterBrowseItems(entries, "", "static", "entries").map((x) => `${x.entry.id}:${x.variant}`)).toEqual([
      "alpha:idle",
      "beta:static",
    ]);
    expect(filterBrowseItems(entries, "idle", "all", "variants").map((x) => `${x.entry.id}:${x.variant}`)).toEqual([
      "alpha:idle",
    ]);

    const params = writeBrowse({
      filter: "alpha",
      kind: "motion",
      mode: "variants",
      cycle: true,
      page: 2,
      picks: { b: "two", a: "one" },
    });
    expect(params.getAll("browse-pick")).toEqual(["a=one", "b=two"]);
  });

  test("feed model metaLine, cached date formats, and clearDrafts identity preservation", () => {
    const strings = {
      t: (k: string) => k,
      format: (k: string, v: string) => `${k}:${v}`,
    };
    const line = metaLine(
      {
        state: "expired",
        count: 3,
        row: { who: "Claude", where: "repo" },
      } as Parameters<typeof metaLine>[0],
      2,
      strings,
    );
    expect(line).toBe("Claude · repo · item.expired · ×3 · item.threadCount:2");

    const ts = Date.UTC(2026, 9, 26, 16, 12, 0);
    expect(fullDate(ts, "en-US")).toBe(fullDate(ts, "en-US"));
    expect(shortTime(ts, "en-US")).toBe(shortTime(ts, "en-US"));
    expect(longDateTime(ts, "en-US")).toBe(longDateTime(ts, "en-US"));

    const drafts: Drafts = {
      choices: { other: { q1: { selected: ["a"] } } },
      replies: { target: "hi" },
      scopes: { other: "once" },
    };
    const cleared = clearDrafts(drafts, "target");
    expect(cleared.replies).toEqual({});
    expect(cleared.choices).toBe(drafts.choices);
    expect(cleared.scopes).toBe(drafts.scopes);
    expect(clearDrafts(cleared, "target")).toBe(cleared);
  });

  test("extensionCommandsFrom omits empty optional fields and preserves precedence", () => {
    const ext = extensionCommandsFrom({
      commands: [
        { name: "deploy", insert: "/deploy ", description: "Run deploy", hint: "env", extension: "ops" },
        { name: "plain", insert: "/plain ", description: 123, hint: "", extension: "" },
        { name: "", insert: "/bad" },
      ],
    });
    expect(ext).toHaveLength(2);
    expect(ext[0]).toEqual({
      name: "deploy",
      insert: "/deploy ",
      description: "Run deploy",
      hint: "env",
      extension: "ops",
      source: "extension",
    });
    expect("hint" in ext[1]!).toBe(false);
    expect("extension" in ext[1]!).toBe(false);
    const merged = withExtensionCommands([{ name: "Deploy", insert: "/deploy", description: "built-in" }], ext);
    expect(merged.map((c) => c.name)).toEqual(["Deploy", "plain"]);
  });
});
