import { describe, expect, test } from "bun:test";
import { sameValue } from "../src/agent-session/acpmux/session-info/sameValue";
import { sameComposerView, sameSessions } from "../src/agent-session/acpmux/composer/composerView";
import {
  fileAttachmentType,
  fileSizeLabel,
  isArchiveFileType,
  isKeyFileType,
  splitFileAttachmentName,
} from "../src/agent-session/acpmux/fileAttachmentModel";
import { CMUX_COMMANDS, mergedCommands } from "../src/agent-session/acpmux/cmuxCommands";
import { CloudInferenceStore } from "../src/agent-session/acpmux/cloudV2Inference";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { resetLinkStore, seedLinkStore, usePathInfo, useSiteInfo } from "../src/agent-session/acpmux/chips/linkStore";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";

describe("wave104 120Hz perf optimizations", () => {
  describe("sameValue zero-alloc object comparison", () => {
    test("matches equal plain objects regardless of key order and rejects extras", () => {
      expect(sameValue({ a: 1, b: [2, 3], c: { d: "x" } }, { c: { d: "x" }, b: [2, 3], a: 1 })).toBe(true);
      expect(sameValue({ a: 1 }, { a: 1, b: undefined })).toBe(false);
      expect(sameValue({ a: 1, b: undefined }, { a: 1 })).toBe(false);
      expect(sameValue({ a: 1, b: 2 }, { a: 1, c: 2 })).toBe(false);
      const nullA = Object.create(null) as Record<string, unknown>;
      const nullB = Object.create(null) as Record<string, unknown>;
      nullA.x = 42;
      nullB.x = 42;
      expect(sameValue(nullA, nullB)).toBe(true);
      expect(sameValue(nullA, { x: 42 })).toBe(false);
    });

    test("handles NaN, Sets, Maps, and prototype safety", () => {
      expect(sameValue({ n: Number.NaN }, { n: Number.NaN })).toBe(true);
      expect(sameValue(new Set([1, 2]), new Set([2, 1]))).toBe(true);
      expect(sameValue(new Map([["k", { v: 1 }]]), new Map([["k", { v: 1 }]]))).toBe(true);
      expect(sameValue({ toString: "own" }, {})).toBe(false);
      expect(sameValue({}, { toString: "own" })).toBe(false);
    });
  });

  describe("composerView sameSessions and sameComposerView", () => {
    const entry = (overrides: Partial<AcpmuxSessionEntry> = {}): AcpmuxSessionEntry =>
      ({
        sessionId: "s1",
        title: "Chat One",
        cwd: "/repo",
        status: "idle",
        updatedAt: 100,
        ...overrides,
      }) as AcpmuxSessionEntry;

    test("ignores OTHER_CHAT_LIVE fields on non-shown sessions and compares own keys strictly", () => {
      const a = [
        entry({ sessionId: "shown", title: "Current" }),
        entry({ sessionId: "other", status: "idle", updatedAt: 1 }),
      ];
      const b = [
        entry({ sessionId: "shown", title: "Current" }),
        entry({ sessionId: "other", status: "running", updatedAt: 999 }),
      ];
      expect(sameSessions(a, b, "shown")).toBe(true);

      const c = [entry({ sessionId: "shown", title: "Current" }), entry({ sessionId: "other", title: "Renamed" })];
      expect(sameSessions(a, c, "shown")).toBe(false);

      // Shown session compares in full (including live fields).
      const d = [
        entry({ sessionId: "shown", status: "running" }),
        entry({ sessionId: "other", status: "idle", updatedAt: 1 }),
      ];
      expect(sameSessions(a, d, "shown")).toBe(false);

      // Extra own key only on `after` with non-undefined value must fail; undefined value matches original Set behavior.
      const extraNonUndef = [
        entry({ sessionId: "shown", title: "Current" }),
        { ...entry({ sessionId: "other" }), harness: "codex" } as AcpmuxSessionEntry,
      ];
      expect(sameSessions(a, extraNonUndef, "shown")).toBe(false);
      const extraUndef = [
        entry({ sessionId: "shown", title: "Current" }),
        { ...entry({ sessionId: "other" }), harness: undefined } as AcpmuxSessionEntry,
      ];
      expect(sameSessions(a, extraUndef, "shown")).toBe(true);
    });

    test("sameComposerView compares keys without allocations and uses sameSessions when started", () => {
      const row = { kind: "user", id: "r1" } as unknown as AcpmuxSnapshot["rows"][number];
      const base = {
        sessionId: "shown",
        connection: "connected",
        rows: [row],
        sessions: [
          entry({ sessionId: "shown", title: "Current" }),
          entry({ sessionId: "other", status: "idle", updatedAt: 10 }),
        ],
      } as unknown as AcpmuxSnapshot;

      const tickOther = {
        ...base,
        rows: [row],
        sessions: [
          entry({ sessionId: "shown", title: "Current" }),
          entry({ sessionId: "other", status: "running", updatedAt: 500 }),
        ],
      } as unknown as AcpmuxSnapshot;

      expect(sameComposerView(base, tickOther)).toBe(true);

      const extraKey = { ...base, extraProp: 1 } as unknown as AcpmuxSnapshot;
      expect(sameComposerView(base, extraKey)).toBe(false);
      expect(sameComposerView(extraKey, base)).toBe(false);
    });
  });

  describe("fileAttachmentModel helpers", () => {
    test("fileAttachmentType matches split('.').at(-1).toLowerCase()", () => {
      for (const sample of ["", "README", "foo.", ".env", "archive.TAR.GZ", "server.PEM", "a/b/c.test.tsx"]) {
        const expected = sample.split(".").at(-1)?.toLowerCase() ?? "";
        expect(fileAttachmentType(sample)).toBe(expected);
      }
      expect(isKeyFileType("pem")).toBe(true);
      expect(isKeyFileType("txt")).toBe(false);
      expect(isArchiveFileType("tgz")).toBe(true);
      expect(isArchiveFileType("pdf")).toBe(false);
    });

    test("splitFileAttachmentName matches Array.from slicing for ASCII, CJK, and emoji names", () => {
      const names = [
        "short.ts",
        "exactly_16_chars",
        "very-long-component-filename-for-testing.tsx",
        "日本語のとても長いファイル名のテストケースです.markdown",
        "🎉🚀🔥_very_long_emoji_filename_with_surrogates_test.json",
        "🎉🚀🔥_short.ts",
      ];
      for (const name of names) {
        const type = fileAttachmentType(name);
        const chars = Array.from(name);
        const tailLength = Math.max(8, type.length + 1);
        const expectedTail = chars.length > tailLength + 8 ? chars.slice(-tailLength).join("") : "";
        const expectedHead = expectedTail ? chars.slice(0, -tailLength).join("") : name;
        expect(splitFileAttachmentName(name, type.length)).toEqual({
          head: expectedHead,
          tail: expectedTail,
        });
      }
    });

    test("fileSizeLabel formats bytes through gigabytes with hoisted Intl options", () => {
      expect(fileSizeLabel(undefined, "en")).toBeUndefined();
      expect(fileSizeLabel(-1, "en")).toBeUndefined();
      expect(fileSizeLabel(0, "en")).toContain("0");
      expect(fileSizeLabel(2048, "en")).toContain("2");
      expect(fileSizeLabel(5 * 1024 * 1024, "en")).toContain("5");
    });
  });

  describe("cmuxCommands mergedCommands", () => {
    test("deduplicates harness commands against cmux commands while preserving skills/prompts", () => {
      const merged = mergedCommands([
        { name: "model", description: "dup run", source: "agent" },
        { name: "model", description: "skill prompt", source: "skill" },
        { name: "custom-cmd", description: "custom", source: "agent" },
        { name: "   ", description: "blank", source: "agent" },
      ]);
      const modelRuns = merged.filter((c) => c.name === "model" && c.source !== "skill");
      const modelSkills = merged.filter((c) => c.name === "model" && c.source === "skill");
      expect(modelRuns).toHaveLength(1);
      expect(modelRuns[0]?.source).toBe("cmux");
      expect(modelSkills).toHaveLength(1);
      expect(merged.some((c) => c.name === "custom-cmd")).toBe(true);
      expect(merged.some((c) => c.name.trim() === "")).toBe(false);
    });

    test("respects custom enabledCmuxActions subset without mutating default set", () => {
      const subset = mergedCommands(undefined, new Set(["help"]));
      expect(subset.some((c) => c.name === "help")).toBe(true);
      expect(subset.some((c) => c.name === "login")).toBe(false);
      // Calling with default argument still includes full CMUX_COMMANDS.
      const full = mergedCommands(undefined);
      expect(full.length).toBeGreaterThanOrEqual(CMUX_COMMANDS.length);
    });
  });

  describe("CloudInferenceStore listener snapshot invalidation", () => {
    test("notifies multiple subscribers safely even when a listener unsubscribes mid-emit", () => {
      const store = new CloudInferenceStore();
      const calls: string[] = [];
      let unsub2: (() => void) | undefined;
      const unsub1 = store.subscribe(() => {
        calls.push("a");
        unsub2?.();
      });
      unsub2 = store.subscribe(() => {
        calls.push("b");
      });
      const unsub3 = store.subscribe(() => {
        calls.push("c");
      });

      // Trigger hear -> changed() twice to exercise snapshot caching & invalidation.
      const payload = { _meta: { "cmux.cloud": { inference: { state: "available" } } } };
      store.hear(payload);
      store.hear(payload);

      // First emit uses snapshot [a, b, c]; unsub2 runs during a, so second emit only hits [a, c].
      expect(calls).toEqual(["a", "b", "c", "a", "c"]);
      unsub1();
      unsub3();
    });
  });

  describe("linkStore seedLinkStore", () => {
    test("seeds paths and sites cleanly via Object.hasOwn iteration", () => {
      resetLinkStore();
      seedLinkStore({
        paths: { "/tmp/demo.ts": { place: "root", folder: false } },
        sites: { "https://example.com": { title: "Example" } },
      });
      function Probe() {
        const p = usePathInfo("/tmp/demo.ts");
        const s = useSiteInfo("https://example.com");
        return createElement("div", null, `${p.info?.place ?? "none"}|${s?.title ?? "none"}`);
      }
      expect(renderToStaticMarkup(createElement(Probe))).toBe("<div>root|Example</div>");
      resetLinkStore();
    });
  });
});
