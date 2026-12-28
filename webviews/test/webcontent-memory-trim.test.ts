// l10n-allow-file: test fixtures and assertions, not shipped UI.
/// <reference types="bun" />
import { expect, test } from "bun:test";
import { heapStats } from "bun:jsc";
import { WorkerPoolManager } from "@pierre/diffs/worker";
import {
  DEFAULT_TWO_GEN_MAX_KEY_LEN,
  createTwoGenCache,
  registerHiddenCacheTrimmer,
  trimConversationCachesForHidden,
} from "../src/agent-session/acpmux/conversation/hiddenStringCache";
import { createStringLru } from "../src/agent-session/acpmux/conversation/jsonParseCache";
import { ENVELOPE_IMAGES_MAX_CHARS, envelopeImages } from "../src/agent-session/acpmux/conversation/toolResult";
import {
  HIDDEN_SENT_IMAGE_MAX_CHARS,
  HIDDEN_SENT_IMAGE_MAX_ENTRIES,
  keepSentImage,
  knownSentImageSize,
  sentImageCacheStats,
  sentImageEntry,
  trimSentImageCacheForHidden,
} from "../src/agent-session/acpmux/conversation/imageEntries";
import {
  HIDDEN_HIGHLIGHT_CACHE_ENTRIES,
  HIDDEN_HIGHLIGHT_CACHE_MAX_BYTES,
  estimateHighlightResultBytes,
  trimHighlightCaches,
} from "../src/agent-session/acpmux/conversation/highlightPool";
import { jsTokens } from "../src/agent-session/acpmux/conversation/jsHighlight";
import { shellTokens } from "../src/agent-session/acpmux/conversation/shellHighlight";
import { typesetTeX } from "../src/agent-session/acpmux/conversation/mathModel";
import {
  COMMAND_CACHE_MAX_CHARS,
  commandAction,
  commandActionsKept,
  commandLine,
  commandLinesKept,
} from "../src/agent-session/acpmux/conversation/commandActions";
import { commandMessage } from "../src/agent-session/acpmux/conversation/agentMessages";
import {
  HIDDEN_THUMB_MAX_CHARS,
  HIDDEN_THUMB_MAX_ENTRIES,
  keepThumb,
  keptThumb,
  trimThumbsForHidden,
} from "../src/agent-session/acpmux/composer/imagePool";
import { AcpWireLog, HIDDEN_WIRE_MAX_ENTRIES, HIDDEN_WIRE_MAX_TEXT_CHARS } from "../src/agent-session/acpmux/wire";
import { AcpmuxDirectClient } from "../src/agent-session/acpmux/direct";
import { ChatSource } from "../src/agent-session/acpmux/rows/chatSource";

function makeHastEntry(lines: number, tag: string) {
  const code: unknown[] = [];
  for (let i = 0; i < lines; i += 1) {
    code.push({
      type: "element",
      tagName: "span",
      properties: { "data-line": i + 1 },
      children: [
        {
          type: "element",
          tagName: "span",
          properties: { style: "color:#569cd6" },
          children: [{ type: "text", value: `const ${tag}_${i} = ` }],
        },
        {
          type: "element",
          tagName: "span",
          properties: { style: "color:#ce9178" },
          children: [{ type: "text", value: `"${"x".repeat(80)}";` }],
        },
      ],
    });
  }
  return { result: { code, themeStyles: ".a{color:#fff}", baseThemeType: "dark" }, options: {} };
}

test("createTwoGenCache enforces default maxKeyLen, per-gen char budget, and registerHiddenCacheTrimmer", () => {
  const cache = createTwoGenCache<string>(100, undefined, 100);
  // Keys over DEFAULT_TWO_GEN_MAX_KEY_LEN are never pinned.
  const hugeKey = "k".repeat(DEFAULT_TWO_GEN_MAX_KEY_LEN + 1);
  cache.set(hugeKey, "v");
  expect(cache.get(hugeKey)).toBeUndefined();

  // Per-gen char budget rotates curr -> prev even when entry count is far below genLimit.
  cache.set("a".repeat(40), "v".repeat(20)); // 60 chars
  cache.set("b".repeat(40), "w".repeat(20)); // +60 > 100 -> rotates a to prev
  cache.set("c".repeat(40), "x".repeat(20)); // +60 > 100 -> rotates b to prev, drops a
  expect(cache.get("a".repeat(40))).toBeUndefined();
  expect(cache.get("b".repeat(40))).toBe("w".repeat(20));

  let customTrimmed = 0;
  const unregister = registerHiddenCacheTrimmer(() => {
    customTrimmed += 1;
    return 1;
  });
  expect(trimConversationCachesForHidden()).toBeGreaterThanOrEqual(2);
  expect(customTrimmed).toBe(1);
  expect(cache.get("b".repeat(40))).toBeUndefined();
  unregister();
});

test("createStringLru enforces total char budget with LRU eviction and clears on hidden trim", () => {
  const lru = createStringLru<{ id: number }>(64, 500, 120);
  let computes = 0;
  const k1 = "1".repeat(50);
  const k2 = "2".repeat(50);
  const k3 = "3".repeat(50);

  lru.getOrCompute(k1, () => ({ id: ++computes }));
  lru.getOrCompute(k2, () => ({ id: ++computes }));
  expect(lru.size).toBe(2);
  expect(lru.totalChars).toBe(100);

  // Touch k1 so k2 becomes oldest; inserting k3 (total 150 > 120) evicts k2.
  expect(lru.getOrCompute(k1, () => ({ id: ++computes })).id).toBe(1);
  lru.getOrCompute(k3, () => ({ id: ++computes }));
  expect(lru.size).toBe(2);
  expect(lru.totalChars).toBe(100);
  expect(lru.getOrCompute(k1, () => ({ id: ++computes })).id).toBe(1);
  expect(lru.getOrCompute(k2, () => ({ id: ++computes })).id).toBe(4);

  // Hidden trim clears all entries and resets totalChars.
  trimConversationCachesForHidden();
  expect(lru.size).toBe(0);
  expect(lru.totalChars).toBe(0);
});

test("toolResult envelopeImages caches active envelopes, bounds retained memory, and clears on hide", () => {
  const makeEnv = (i: number, size: number) =>
    JSON.stringify({
      content: [
        { type: "image", mimeType: "image/png", data: `${i.toString(36).padStart(4, "0")}${"A".repeat(size)}` },
      ],
    });
  const first = makeEnv(1, 200_000);
  const a = envelopeImages(first);
  const b = envelopeImages(first);
  expect(a).toHaveLength(1);
  expect(b).toBe(a); // Active envelope hits O(1) cache.

  // Pump 25 envelopes (~400 KB key + ~400 KB value each = ~20 MB total): oldest must evict under ENVELOPE_IMAGES_MAX_CHARS.
  expect(ENVELOPE_IMAGES_MAX_CHARS).toBe(4_000_000);
  for (let i = 2; i <= 25; i += 1) {
    expect(envelopeImages(makeEnv(i, 400_000))).toHaveLength(1);
  }
  const afterEvict = envelopeImages(first);
  expect(afterEvict).not.toBe(a);

  // Hidden trim clears envelope cache cleanly.
  trimConversationCachesForHidden();
  const afterHide = envelopeImages(first);
  expect(afterHide).not.toBe(afterEvict);
});

test("imageEntries trimSentImageCacheForHidden sheds base64 data URLs while preserving measured sizes", () => {
  trimSentImageCacheForHidden(0, 0);
  for (let i = 0; i < 20; i += 1) {
    keepSentImage(`mem-trim-img-${i}`, {
      src: `data:image/png;base64,${i.toString().padStart(4, "0")}${"B".repeat(500_000)}`,
      size: { width: 1200 + i, height: 800 },
    });
  }
  expect(sentImageCacheStats().entries).toBe(20);
  expect(sentImageCacheStats().chars).toBeGreaterThan(10_000_000);

  const dropped = trimConversationCachesForHidden();
  expect(dropped).toBeGreaterThanOrEqual(16);
  const after = sentImageCacheStats();
  expect(after.entries).toBeLessThanOrEqual(HIDDEN_SENT_IMAGE_MAX_ENTRIES);
  expect(after.chars).toBeLessThanOrEqual(HIDDEN_SENT_IMAGE_MAX_CHARS);

  // Newest entries remain warm; evicted entries keep their measured natural size (zero layout shift).
  expect(sentImageEntry("mem-trim-img-19")).toBeDefined();
  expect(sentImageEntry("mem-trim-img-0")).toBeUndefined();
  expect(knownSentImageSize("mem-trim-img-0")).toEqual({ width: 1200, height: 800 });
});

test("highlightPool trimHighlightCaches enforces HIDDEN_HIGHLIGHT_CACHE_MAX_BYTES on large HAST trees", () => {
  const prevRaf = (globalThis as Record<string, unknown>).requestAnimationFrame;
  const prevCaf = (globalThis as Record<string, unknown>).cancelAnimationFrame;
  (globalThis as Record<string, unknown>).requestAnimationFrame = () => 1;
  (globalThis as Record<string, unknown>).cancelAnimationFrame = () => {};
  try {
    const pool = new WorkerPoolManager(
      {
        workerFactory: () =>
          ({
            postMessage() {},
            terminate() {},
            addEventListener() {},
            removeEventListener() {},
          }) as unknown as Worker,
        poolSize: 1,
        totalASTLRUCacheSize: 512,
      },
      { langs: [] },
    );
    const { fileCache, diffCache } = pool.inspectCaches();

    const bigEntry = makeHastEntry(1200, "big");
    expect(estimateHighlightResultBytes(bigEntry)).toBeGreaterThan(500_000);

    for (let i = 0; i < 40; i += 1) {
      fileCache.set(`big-file-${i}`, makeHastEntry(1200, `f${i}`) as never);
    }
    for (let i = 0; i < 40; i += 1) {
      diffCache.set(`small-diff-${i}`, {
        result: { code: { additionLines: [], deletionLines: [] } },
        options: {},
      } as never);
    }

    const evicted = trimHighlightCaches(pool, HIDDEN_HIGHLIGHT_CACHE_ENTRIES, HIDDEN_HIGHLIGHT_CACHE_MAX_BYTES);
    expect(evicted).toBeGreaterThanOrEqual(38);
    // Large HAST entries are evicted down to the 2 MB byte budget, keeping newest warm.
    expect(fileCache.size).toBeLessThanOrEqual(4);
    expect(fileCache.has("big-file-39")).toBe(true);
    expect(fileCache.has("big-file-0")).toBe(false);
    // Tiny entries still keep up to HIDDEN_HIGHLIGHT_CACHE_ENTRIES (32).
    expect(diffCache.size).toBe(HIDDEN_HIGHLIGHT_CACHE_ENTRIES);

    pool.terminate();
  } finally {
    if (prevRaf === undefined) delete (globalThis as Record<string, unknown>).requestAnimationFrame;
    else (globalThis as Record<string, unknown>).requestAnimationFrame = prevRaf;
    if (prevCaf === undefined) delete (globalThis as Record<string, unknown>).cancelAnimationFrame;
    else (globalThis as Record<string, unknown>).cancelAnimationFrame = prevCaf;
  }
});

test("commandActions, agentMessages, jsHighlight, shellHighlight, mathModel, and imagePool respect byte caps and hidden trim", () => {
  trimConversationCachesForHidden();

  // Oversized heredoc command (> COMMAND_CACHE_MAX_CHARS) is never cached.
  const hugeCmd = `cat <<EOF > /tmp/huge.json\n${"x".repeat(COMMAND_CACHE_MAX_CHARS + 5000)}\nEOF`;
  commandAction(hugeCmd);
  commandLine(hugeCmd, "cleaned", true);
  commandMessage(hugeCmd);
  expect(commandActionsKept()).toBe(0);
  expect(commandLinesKept()).toBe(0);

  // Normal commands, scripts, math, and thumbnails cache while visible and release on hidden trim.
  for (let i = 0; i < 80; i += 1) {
    const cmd = `echo "item_${i}_${"a".repeat(12_000)}"`;
    commandAction(cmd);
    commandLine(cmd, "cleaned", true);
    commandMessage(cmd);
    shellTokens(cmd);
    jsTokens(`const x_${i} = "${"b".repeat(12_000)}";`);
  }
  const fakeKatex = {
    renderToString: (tex: string) => `<span class="katex">${tex}${"<span>y</span>".repeat(2000)}</span>`,
  } as never;
  for (let i = 0; i < 40; i += 1) {
    typesetTeX(fakeKatex, `x_{${i}} + y_{${i}}`, true);
  }
  for (let i = 0; i < 30; i += 1) {
    keepThumb(`t-${i}`, { url: `data:image/jpeg;base64,${"T".repeat(100_000)}`, width: 100, height: 100 });
  }

  // Char budget caps commandActions/commandLines well below entry counts.
  expect(commandActionsKept()).toBeLessThanOrEqual(45);
  expect(commandLinesKept()).toBeLessThanOrEqual(45);

  const dropped = trimConversationCachesForHidden();
  expect(dropped).toBeGreaterThan(20);
  expect(commandActionsKept()).toBe(0);
  expect(commandLinesKept()).toBe(0);
  expect(trimThumbsForHidden()).toBe(0);
  expect(keptThumb("t-29")).toBeDefined();
  expect(keptThumb("t-0")).toBeUndefined();
  expect(HIDDEN_THUMB_MAX_ENTRIES).toBe(8);
  expect(HIDDEN_THUMB_MAX_CHARS).toBe(512_000);
});

test("AcpWireLog.trimForHidden trims old entries when inspector is closed and preserves counters", () => {
  const wire = new AcpWireLog();
  for (let i = 0; i < 160; i += 1) {
    wire.received(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: { i, body: "W".repeat(20_000) } }));
  }
  const beforeEntries = wire.entries().length;
  expect(beforeEntries).toBeGreaterThan(80);

  // While an inspector listener is attached, hidden trim does not discard live inspected logs.
  const unsubscribe = wire.subscribe(() => {});
  expect(wire.trimForHidden()).toBe(0);
  expect(wire.entries().length).toBe(beforeEntries);
  unsubscribe();

  // With inspector closed, hidden trim drops old frames down to hidden byte/entry caps.
  const trimmed = wire.trimForHidden();
  expect(trimmed).toBeGreaterThan(0);
  expect(wire.entries().length).toBeLessThanOrEqual(HIDDEN_WIRE_MAX_ENTRIES);
  expect(wire.stats().textChars).toBeLessThanOrEqual(HIDDEN_WIRE_MAX_TEXT_CHARS);
});

test("ChatSource.trimHidden evicts off-chat kept windows while keeping the active chat", () => {
  const source = new ChatSource(() => Promise.resolve({}), {
    context: () => ({}) as never,
    rows: () => {},
    fell: () => {},
  });
  const kept = (source as unknown as { kept: Map<string, unknown> }).kept;
  kept.set("chat-a", { snapshot: {}, adapter: {} });
  kept.set("chat-b", { snapshot: {}, adapter: {} });
  kept.set("chat-c", { snapshot: {}, adapter: {} });

  expect(source.trimHidden("chat-b")).toBe(2);
  expect(kept.has("chat-b")).toBe(true);
  expect(kept.has("chat-a")).toBe(false);
  expect(kept.has("chat-c")).toBe(false);

  source.dispose();
  expect(kept.size).toBe(0);
});

test("JSC retained heap after hidden trim drops sharply across multi-chat heavy tool/image workload", () => {
  trimConversationCachesForHidden();
  trimSentImageCacheForHidden(0, 0);
  trimThumbsForHidden(0, 0);
  for (let i = 0; i < 3; i += 1) Bun.gc(true);
  const baseline = heapStats().heapSize;

  const jsonLru = createStringLru<unknown>(256);
  for (let i = 0; i < 60; i += 1) {
    const raw = JSON.stringify({ idx: i, items: Array.from({ length: 80 }, (_, k) => ({ k, text: "z".repeat(400) })) });
    jsonLru.getOrCompute(raw, (s) => JSON.parse(s));
    keepSentImage(`heap-img-${i}`, {
      src: `data:image/png;base64,${i.toString().padStart(4, "0")}${"I".repeat(500_000)}`,
      size: { width: 1000, height: 800 },
    });
    const env = JSON.stringify({
      content: [
        { type: "image", mimeType: "image/png", data: `${i.toString().padStart(4, "0")}${"E".repeat(350_000)}` },
      ],
    });
    envelopeImages(env);
  }
  for (let i = 0; i < 3; i += 1) Bun.gc(true);
  const peakDelta = heapStats().heapSize - baseline;

  trimConversationCachesForHidden();
  for (let i = 0; i < 3; i += 1) Bun.gc(true);
  const afterTrimDelta = heapStats().heapSize - baseline;

  expect(peakDelta).toBeGreaterThan(15 * 1024 * 1024);
  expect(afterTrimDelta).toBeLessThan(12 * 1024 * 1024);
  expect(afterTrimDelta).toBeLessThan(peakDelta * 0.4);
});

test("AcpmuxDirectClient bounds promptImageUrls by bytes/count and clears caches on hidden trim and close", async () => {
  const wire = new AcpWireLog();
  for (let i = 0; i < 160; i += 1) {
    wire.received(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: { i, body: "P".repeat(20_000) } }));
  }
  const fakeSocket = {
    readyState: 1,
    send() {},
    close() {},
    addEventListener() {},
    removeEventListener() {},
  } as unknown as WebSocket;
  const DirectCtor = AcpmuxDirectClient as unknown as new (
    host: { wsUrl: string; token: string; sessionId?: string },
    listener: () => void,
    onLost: (() => void) | undefined,
    openSocket: () => WebSocket,
    gitRoute: "native",
    wire: AcpWireLog,
  ) => AcpmuxDirectClient;
  const client = new DirectCtor(
    { wsUrl: "ws://127.0.0.1:0/acp", token: "t", sessionId: "chat-active" },
    () => {},
    undefined,
    () => fakeSocket,
    "native",
    wire,
  );
  let reads = 0;
  const internals = client as unknown as {
    readPromptImage: (id: string) => Promise<{ mimeType: string; data: string } | undefined>;
    promptImageUrls: Map<string, string>;
    promptImageUrlChars: number;
    leftRows: Map<string, unknown>;
    chatRows: ChatSource;
    trimHiddenMemory: () => void;
    hiddenTrimTimer?: ReturnType<typeof setTimeout>;
  };
  internals.readPromptImage = async (id: string) => {
    reads += 1;
    return { mimeType: "image/png", data: `${id}:${"X".repeat(1_500_000)}` };
  };

  // Load 8 x 1.5 MB = 12 MB of prompt images; byte cap (8M chars) must evict oldest entries.
  for (let i = 0; i < 8; i += 1) {
    const url = await client.promptImage(`img-${i}`);
    expect(url?.startsWith("data:image/png;base64,")).toBe(true);
  }
  expect(reads).toBe(8);
  expect(internals.promptImageUrls.size).toBeLessThanOrEqual(5);
  expect(internals.promptImageUrlChars).toBeLessThanOrEqual(8_000_000);
  // Newest image hits cache without re-reading; evicted oldest transparently re-reads.
  await client.promptImage("img-7");
  expect(reads).toBe(8);
  await client.promptImage("img-0");
  expect(reads).toBe(9);

  // Seed leftRows and off-chat chatRows, then verify close() clears everything cleanly.
  internals.leftRows.set("chat-old", new Map());
  const keptWindows = (internals.chatRows as unknown as { kept: Map<string, unknown> }).kept;
  keptWindows.set("chat-old", { snapshot: {}, adapter: {} });
  keptWindows.set("chat-active", { snapshot: {}, adapter: {} });

  expect(internals.chatRows.trimHidden("chat-active")).toBe(1);
  expect(keptWindows.has("chat-active")).toBe(true);
  expect(wire.trimForHidden()).toBeGreaterThan(0);

  client.close();
  expect(internals.promptImageUrls.size).toBe(0);
  expect(internals.promptImageUrlChars).toBe(0);
  expect(internals.leftRows.size).toBe(0);
  expect(keptWindows.size).toBe(0);
});
