import { describe, expect, test } from "bun:test";
import { decodeText } from "../src/agent-session/acpmux/attachments";
import { senderProgram } from "../src/agent-session/acpmux/conversation/incomingMessage";
import { boundedNativeText } from "../src/agent-session/acpmux/header/nativeRowTools";
import { looksLikeText } from "../src/pages/home-channels/attachmentService";
import { utf8ByteLength, utf8Encoder, utf8TrimTailToBytes } from "../src/ui/utf8";

describe("Wave 52 — Shared ui/utf8 codecs, zero-alloc byte-cap fast paths & O(log N) handoff tail trim", () => {
  test("utf8TrimTailToBytes matches naive slice(1) loop bit-for-bit across ASCII, CJK, and emoji in O(log N) encodes", () => {
    const samples = [
      "a".repeat(200),
      "こんにちは世界".repeat(40),
      "🚀🔥✨🎉".repeat(50),
      `abc${"中".repeat(20)}🚀${"x".repeat(30)}`,
    ];
    for (const sample of samples) {
      for (const limit of [0, 1, 5, 16, 64, 100, 1000]) {
        let naive = sample;
        while (utf8ByteLength(naive) > limit) naive = naive.slice(1);
        const fast = utf8TrimTailToBytes(sample, limit);
        expect(fast.text).toBe(naive);
        expect(fast.bytes).toBe(utf8ByteLength(naive));
        expect(fast.bytes).toBeLessThanOrEqual(limit);
      }
    }

    // Performance bound: trimming a 100 KB string to 65,536 bytes must take O(log N) encodes, not ~35,000.
    const big = "a".repeat(100_000);
    const realEncode = utf8Encoder.encode.bind(utf8Encoder);
    let encodeCalls = 0;
    utf8Encoder.encode = ((input?: string) => {
      encodeCalls += 1;
      return realEncode(input);
    }) as typeof utf8Encoder.encode;
    try {
      const result = utf8TrimTailToBytes(big, 65_536);
      expect(result.bytes).toBe(65_536);
      expect(result.text.length).toBe(65_536);
      expect(encodeCalls).toBeLessThan(25);
    } finally {
      utf8Encoder.encode = realEncode;
    }
  });

  test("incomingMessage, attachments, attachmentService, and nativeRowTools allocate 0 TextEncoder/TextDecoder instances per call", () => {
    const scope = globalThis as Record<string, unknown>;
    const OrigEncoder = scope.TextEncoder;
    const OrigDecoder = scope.TextDecoder;
    let constructed = 0;
    scope.TextEncoder = class {
      constructor() {
        constructed += 1;
        throw new Error("Unexpected per-call TextEncoder construction");
      }
    };
    scope.TextDecoder = class {
      constructor() {
        constructed += 1;
        throw new Error("Unexpected per-call TextDecoder construction");
      }
    };
    try {
      const realEncode = utf8Encoder.encode.bind(utf8Encoder);
      let encodeCalls = 0;
      utf8Encoder.encode = ((input?: string) => {
        encodeCalls += 1;
        return realEncode(input);
      }) as typeof utf8Encoder.encode;
      try {
        for (let i = 0; i < 100; i += 1) {
          expect(senderProgram({ program: { name: "claude", path: "/usr/local/bin/claude" } })).toEqual({
            name: "claude",
            path: "/usr/local/bin/claude",
          });
          expect(boundedNativeText(`Tab title ${i}`)).toBe(`Tab title ${i}`);
        }
        // Short paths (<=85 chars) and short labels hit utf8ExceedsBytes O(1) fast path with 0 encode() allocations.
        expect(encodeCalls).toBe(0);
      } finally {
        utf8Encoder.encode = realEncode;
      }

      const bytes = utf8Encoder.encode("hello world\n");
      for (let i = 0; i < 100; i += 1) {
        expect(decodeText(bytes)).toBe("hello world\n");
        expect(looksLikeText(bytes, true)).toBe(true);
      }
      expect(constructed).toBe(0);
    } finally {
      scope.TextEncoder = OrigEncoder;
      scope.TextDecoder = OrigDecoder;
    }
  });
});
