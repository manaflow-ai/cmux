import { describe, expect, spyOn, test } from "bun:test";
import { JSDOM } from "jsdom";
import { MAX_MESSAGE_BYTES, messageTooLong } from "../src/agent-session/acpmux/changes/gitWrite";
import { decodeGitQuotedPath } from "../src/diff-stream";
import { TextUpload } from "../src/pages/home-channels/textUpload";
import { NARROW_STRIP, revealInStrip } from "../src/pages/settings/components/sectionStrip";
import { utf8ByteLength, utf8Encoder, utf8ExceedsBytes } from "../src/ui/utf8";

describe("ui/utf8 fast-path bounds and shared singletons", () => {
  test("utf8ExceedsBytes matches TextEncoder across ASCII, multi-byte, emoji, and lone surrogates", () => {
    const oracle = new TextEncoder();
    const samples = [
      "",
      "hello",
      "café",
      "日本語テスト",
      "🚀🔥✨",
      "a\ud800b",
      "x".repeat(64),
      "中".repeat(22),
      "🚀".repeat(17),
    ];
    for (const sample of samples) {
      const exact = oracle.encode(sample).byteLength;
      expect(utf8ByteLength(sample)).toBe(exact);
      for (const cap of [0, 1, 3, 4, exact - 1, exact, exact + 1, exact * 3, 100]) {
        if (cap < 0) continue;
        expect(utf8ExceedsBytes(sample, cap)).toBe(exact > cap);
      }
    }
  });

  test("utf8ExceedsBytes and messageTooLong skip TextEncoder.encode outside the [cap/3, cap] band", () => {
    const spy = spyOn(utf8Encoder, "encode");
    try {
      expect(utf8ExceedsBytes("short commit message", 1024)).toBe(false);
      expect(utf8ExceedsBytes("x".repeat(1025), 1024)).toBe(true);
      expect(messageTooLong("feat: fast path commit message")).toBe(false);
      expect(messageTooLong("a".repeat(MAX_MESSAGE_BYTES + 1))).toBe(true);
      expect(spy).toHaveBeenCalledTimes(0);

      // Inside [MAX_MESSAGE_BYTES / 3, MAX_MESSAGE_BYTES], exact encoding runs.
      const multiByteOver = "中".repeat(Math.floor(MAX_MESSAGE_BYTES / 3) + 1);
      expect(messageTooLong(multiByteOver)).toBe(true);
      expect(spy).toHaveBeenCalledTimes(1);
    } finally {
      spy.mockRestore();
    }
  });
});

describe("diff-stream decodeGitQuotedPath with shared UTF-8 singletons", () => {
  test("decodes octal UTF-8, named escapes, emoji, and literal backslashes identically", () => {
    expect(decodeGitQuotedPath("plain/file.ts")).toBe("plain/file.ts");
    expect(decodeGitQuotedPath("caf\\303\\251.ts")).toBe("café.ts");
    expect(decodeGitQuotedPath('a\\tb\\nc\\\\d\\"e')).toBe('a\tb\nc\\d"e');
    expect(decodeGitQuotedPath("dir/🚀_\\346\\227\\245.txt")).toBe("dir/🚀_日.txt");
    expect(decodeGitQuotedPath("keep\\xunknown")).toBe("keep\\xunknown");
  });
});

describe("home-channels TextUpload with shared utf8Encoder", () => {
  test("computes exact UTF-8 size and slices across chunk boundaries", async () => {
    const text = "prefix-" + "🚀".repeat(9000) + "-suffix";
    const upload = new TextUpload(text);
    const exactBytes = new TextEncoder().encode(text);
    expect(upload.size).toBe(exactBytes.byteLength);
    const slice = upload.slice(7, 7 + 16);
    expect(await slice.text()).toBe("🚀".repeat(4));
  });
});

describe("sectionStrip cached MediaQueryList via ui/mediaQuery", () => {
  test("revealInStrip reuses cached MediaQueryList across repeated calls", () => {
    const dom = new JSDOM('<!doctype html><html><body><nav id="strip"><a id="link">A</a></nav></body></html>', {
      url: "http://localhost/",
    });
    let matchMediaCalls = 0;
    const fakeMql = {
      matches: false,
      media: NARROW_STRIP,
      addEventListener() {},
      removeEventListener() {},
    } as unknown as MediaQueryList;
    (dom.window as unknown as { matchMedia: (q: string) => MediaQueryList }).matchMedia = () => {
      matchMediaCalls += 1;
      return fakeMql;
    };
    const strip = dom.window.document.getElementById("strip")!;
    const link = dom.window.document.getElementById("link")!;
    for (let i = 0; i < 20; i += 1) {
      revealInStrip(strip, link);
    }
    expect(matchMediaCalls).toBe(1);
    dom.window.close();
  });
});
