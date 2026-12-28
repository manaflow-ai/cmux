import { describe, expect, test } from "bun:test";
import { pullRequestUrl } from "../src/agent-session/acpmux/prReview";
import { safeExternalUrl } from "../src/agent-session/acpmux/session-info/native/links";
import { computedColorToHex, parseHexRgba } from "../src/pages/editor/colors";
import { parseViewBoxSize } from "../src/pages/markdown/diagramZoomModel";
import { githubSlug, parseLink } from "../src/pages/markdown/links";
import { parseDotenv } from "../src/pages/shared/dotenv";
import { formatString, isRtlLanguage, resolveLanguage } from "../src/pages/shared/i18n";

describe("PR #2ap runtime perf regressions", () => {
  test("i18n zero-split isRtlLanguage, resolveLanguage, and formatString fast-skip preserve exact output", () => {
    expect(isRtlLanguage("ar-SA")).toBe(true);
    expect(isRtlLanguage("he_IL")).toBe(true);
    expect(isRtlLanguage("en-US")).toBe(false);
    expect(isRtlLanguage("fa")).toBe(true);

    expect(resolveLanguage(["zh_TW"], ["en", "zh-Hans", "zh-Hant"])).toBe("zh-Hant");
    expect(resolveLanguage(["zh_CN"], ["en", "zh-Hans", "zh-Hant"])).toBe("zh-Hans");
    expect(resolveLanguage(["en_US"], ["en", "fr"])).toBe("en");

    expect(formatString("Plain label", ["ignored"])).toBe("Plain label");
    expect(formatString("Hello %@, %2$d of %1$lld (100%%)", ["10", "3"])).toBe("Hello 10, 3 of 10 (100%)");
  });

  test("dotenv fast-skip preserves plain quoted, escaped quoted, and inline comment parsing", () => {
    const parsed = parseDotenv(
      [
        'PLAIN="hello world"',
        'ESCAPED="line1\\nline2\\r\\\\"',
        "UNQUOTED=abc # trailing comment",
        "NO_HASH=value123",
      ].join("\n"),
    );
    expect(parsed).toEqual([
      { name: "PLAIN", value: "hello world" },
      { name: "ESCAPED", value: "line1\nline2\r\\" },
      { name: "UNQUOTED", value: "abc" },
      { name: "NO_HASH", value: "value123" },
    ]);
  });

  test("editor colors hoisted RegExps and branch-free hex encoding match rgb, srgb, and hex parsing", () => {
    expect(computedColorToHex("rgb(15, 160, 255)")).toBe("#0fa0ffff");
    expect(computedColorToHex("rgba(100%, 50%, 0%, 0.5)")).toBe("#ff800080");
    expect(computedColorToHex("color(srgb 1 0.5 0 / 0.25)")).toBe("#ff800040");
    expect(computedColorToHex("not-a-color")).toBeNull();
    expect(parseHexRgba("#0fa")).toEqual([0, 255, 170, 255]);
    expect(parseHexRgba("#01020304")).toEqual([1, 2, 3, 4]);
    expect(parseHexRgba("bad")).toBeNull();
  });

  test("markdown links and diagramZoomModel hoisted RegExps preserve link classification, slugs, and viewBox parsing", () => {
    expect(parseLink("#intro")).toEqual({ kind: "anchor", href: "#intro", path: "", anchor: "intro" });
    expect(parseLink("mailto:hi@example.com").kind).toBe("mail");
    expect(parseLink("https://example.com/docs").kind).toBe("external");
    expect(parseLink("cmux://workspace/ws_1").kind).toBe("app");
    expect(parseLink("javascript:alert(1)").kind).toBe("unsafe");
    expect(parseLink("./guide.md?ref=1#sec")).toEqual({
      kind: "markdown",
      href: "./guide.md?ref=1#sec",
      path: "./guide.md",
      anchor: "sec",
    });
    expect(githubSlug("Hello, World! 2026_v1")).toBe("hello-world-2026_v1");

    expect(parseViewBoxSize("0, 0 640 480")).toEqual({ width: 640, height: 480 });
    expect(parseViewBoxSize("0 0 0 100")).toBeNull();
    expect(parseViewBoxSize(null)).toBeNull();
  });

  test("pullRequestUrl and safeExternalUrl fast paths preserve 100% WHATWG URL parity", () => {
    expect(pullRequestUrl("https://github.com/org/repo/PULL/42?x=/pull/")).toBeUndefined();
    expect(pullRequestUrl("https://github.com/org/repo\\pull\\42")).toBe("https://github.com/org/repo/pull/42");
    expect(pullRequestUrl("https://github.com/org/repo/pu\tll/42")).toBe("https://github.com/org/repo/pull/42");
    expect(safeExternalUrl("https://example.com/?a='b'")).toBe("https://example.com/?a=%27b%27");
    expect(pullRequestUrl("https://github.com/manaflow-ai/cmux/pull/90235/files?w=1#diff")).toBe(
      "https://github.com/manaflow-ai/cmux/pull/90235",
    );
    expect(pullRequestUrl("https://github.com/manaflow-ai/cmux/issues/90235")).toBeUndefined();
    expect(pullRequestUrl("https://github.com/manaflow-ai/cmux/pull/12/../issues/1")).toBeUndefined();
    expect(pullRequestUrl("https://github.com/manaflow-ai/cmux/pull/12/%2e%2e/issues/1")).toBeUndefined();
    expect(pullRequestUrl("https://github.com/manaflow-ai/../pull/12")).toBeUndefined();
    expect(pullRequestUrl("https://user@github.com/manaflow-ai/cmux/pull/12")).toBeUndefined();

    const cases = [
      "https://Example.COM",
      "HTTPS://Example.COM/Path/To/Page?a=1#frag",
      "https://example.com?q=1",
      "https://example.com/a/b/../c",
      "https://example.com/a/b/%2e%2e/c",
      "https://example.com:443/default-port",
      "http://localhost:5173/dev",
      "https://xn--bcher-kva.example/guide",
      "https://xn--invalid---/guide",
      "https://user:pass@example.com/secret",
      "javascript:alert(1)",
    ];
    for (const raw of cases) {
      let expected: string | undefined;
      try {
        const parsed = new URL(raw);
        if (
          (parsed.protocol === "http:" || parsed.protocol === "https:") &&
          parsed.hostname &&
          !parsed.username &&
          !parsed.password
        ) {
          expected = parsed.toString();
        }
      } catch {
        expected = undefined;
      }
      expect(safeExternalUrl(raw)).toBe(expected);
    }
  });
});
