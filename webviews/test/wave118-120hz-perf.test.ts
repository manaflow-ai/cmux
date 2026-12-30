import { describe, expect, test } from "bun:test";
import {
  currentLanguage,
  setPaneLanguage,
  subscribeLanguage,
  translate,
  translateKey,
} from "../src/agent-session/acpmux/i18n";
import { GuestPrompts } from "../src/agent-session/guest/guestPrompts";
import { attemptId, joinName } from "../src/agent-session/guest/redeem";
import {
  isImageMedia,
  isVideoFile,
  prepareAnnotationAttachments,
} from "../src/agent-session/acpmux/annotations/annotationAttachments";
import { relevantModelSections } from "../src/agent-session/acpmux/relevantModels";
import { parseVideoInfo, withPickedFrames } from "../src/agent-session/acpmux/composer/videoAttachments";
import { deliverDictation, readLevel, subscribeLevel } from "../src/agent-session/acpmux/dictation";

function memoryStorage(): Storage {
  const map = new Map<string, string>();
  return {
    get length() {
      return map.size;
    },
    clear() {
      map.clear();
    },
    getItem(k: string) {
      return map.get(k) ?? null;
    },
    key(i: number) {
      return Array.from(map.keys())[i] ?? null;
    },
    removeItem(k: string) {
      map.delete(k);
    },
    setItem(k: string, v: string) {
      map.set(k, v);
    },
  };
}

describe("Wave 118: 120Hz hot-path optimizations", () => {
  test("i18n translateKey fast-paths plain strings, protects Object.prototype keys, and COW notifies", () => {
    const prev = (globalThis as { __cmuxPaneStrings?: Record<string, Record<string, string>> }).__cmuxPaneStrings;
    (globalThis as { __cmuxPaneStrings?: Record<string, Record<string, string>> }).__cmuxPaneStrings = {
      en: { "wave118.plain": "Plain label", "wave118.fmt": "Hi {name} {toString}" },
      ja: { "wave118.plain": "プレーン" },
    };
    const prevLang = currentLanguage();
    try {
      expect(translateKey("wave118.plain" as never, {}, "en")).toBe("Plain label");
      expect(translateKey("wave118.fmt" as never, { name: "Ada" }, "en")).toBe("Hi Ada {toString}");
      expect(translate("wave118.plain" as never, undefined, "en")).toBe("Plain label");

      const seen: string[] = [];
      let unsub2 = () => {};
      const unsub1 = subscribeLanguage(() => {
        seen.push("1");
        unsub2();
      });
      unsub2 = subscribeLanguage(() => seen.push("2"));

      setPaneLanguage("ja");
      expect(seen).toEqual(["1"]);
      setPaneLanguage("en");
      expect(seen).toEqual(["1", "1"]);
      unsub1();
    } finally {
      (globalThis as { __cmuxPaneStrings?: Record<string, Record<string, string>> }).__cmuxPaneStrings = prev;
      setPaneLanguage(prevLang);
    }
  });

  test("GuestPrompts hex clientId, COW listeners, and indexed unsent()", () => {
    const storage = memoryStorage();
    const gp = new GuestPrompts("share-1", storage, (bytes) => {
      for (let i = 0; i < bytes.length; i += 1) bytes[i] = i;
      return bytes;
    });
    const seen: string[] = [];
    let unsub2 = () => {};
    const unsub1 = gp.subscribe(() => {
      seen.push("1");
      unsub2();
    });
    unsub2 = gp.subscribe(() => seen.push("2"));

    const added = gp.add("hello world");
    expect(added.clientId).toBe("000102030405060708090a0b0c0d0e0f");
    expect(gp.unsent().length).toBe(1);
    expect(seen).toEqual(["1"]);

    gp.update({ client_id: added.clientId, state: "approved" });
    expect(gp.unsent().length).toBe(0);
    expect(seen).toEqual(["1", "1"]);
    unsub1();
  });

  test("redeem joinName counts surrogate pairs accurately without Array.from and attemptId produces hex", () => {
    expect(joinName("Alice   Smith")).toBe("Alice Smith");
    expect(joinName("Line1\nLine2")).toBeUndefined();
    expect(joinName("a".repeat(64))).toBe("a".repeat(64));
    expect(joinName("a".repeat(65))).toBeUndefined();
    // 64 surrogate-pair emoji = 128 UTF-16 code units, 64 code points -> valid; 65 -> invalid.
    const emoji64 = "🚀".repeat(64);
    expect(joinName(emoji64)).toBe(emoji64);
    expect(joinName("🚀".repeat(65))).toBeUndefined();

    const storage = memoryStorage();
    const id = attemptId("share-2", storage, (bytes) => {
      bytes.fill(0xab);
      return bytes;
    });
    expect(id).toBe("ab".repeat(16));
  });

  test("annotationAttachments MIME lookup and empty batch", async () => {
    expect(isVideoFile({ name: "clip.webm", type: "" })).toBe(true);
    expect(isImageMedia({ name: "icon.svg", type: "" })).toBe(true);
    expect(await prepareAnnotationAttachments([], { kind: "drop", takesImages: true })).toEqual({
      attachments: [],
      errors: [],
      notes: [],
    });
  });

  test("relevantModelSections groups families without Array.from", () => {
    const models = [
      { id: "anthropic/claude-opus-4-5", name: "Claude Opus 4.5", family: "opus" },
      { id: "anthropic/claude-opus-4-6", name: "Claude Opus 4.6", family: "opus" },
      { id: "openai/gpt-5-2", name: "GPT 5.2", family: "gpt" },
    ];
    const sections = relevantModelSections(models, undefined);
    expect(sections.shown.map((m) => m.id)).toContain("anthropic/claude-opus-4-6");
    expect(sections.shown.map((m) => m.id)).toContain("openai/gpt-5-2");
    expect(sections.more.map((m) => m.id)).toContain("anthropic/claude-opus-4-5");
  });

  test("videoAttachments parseVideoInfo and withPickedFrames avoid flatMap and Set spread per frame", () => {
    const parsed = parseVideoInfo({
      durationMs: 4000,
      width: 1920,
      height: 1080,
      poster: "data:image/jpeg;base64,AA==",
      frames: [{ atMs: 0, data: "f0" }, null, { atMs: 1000, data: "f1" }],
    });
    expect(parsed).toBeDefined();
    expect(parsed!.frames.length).toBe(2);

    const updated = withPickedFrames(
      parsed!,
      {
        frames: [
          { atMs: 50, data: "p0" },
          { atMs: 2000, data: "p1" },
        ],
      },
      new Set([0]),
    );
    expect(updated.picked).toBe(true);
    expect(updated.frames[0]?.scene).toBe(true);
    expect(updated.frames[1]?.scene).toBeUndefined();
  });

  test("dictation setLevel shifts wave buffer in 1 allocation and COW notifies listeners", () => {
    const seen: string[] = [];
    let unsub2 = () => {};
    const unsub1 = subscribeLevel(() => {
      seen.push("1");
      unsub2();
    });
    unsub2 = subscribeLevel(() => seen.push("2"));

    deliverDictation({ state: "listening", text: "", level: 0.75, cancelled: false });
    expect(readLevel().at(-1)).toBe(0.75);
    expect(seen).toEqual(["1"]);

    deliverDictation({ state: "idle", text: "", level: 0, cancelled: false });
    expect(readLevel().every((v) => v === 0)).toBe(true);
    expect(seen).toEqual(["1", "1"]);
    unsub1();
  });
});
