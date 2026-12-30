import { afterEach, describe, expect, test } from "bun:test";
import { LIVE_LINE_TOKENS_KEY, configureLiveLineTokens } from "../src/agent-session/acpmux/conversation/liveLineTokens";
import {
  STREAMING_STYLE_KEY,
  configureStreamingStyle,
  lineEdge,
  streamingStyle,
} from "../src/agent-session/acpmux/conversation/streamingStyle";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { copyHref, markdownHtml } from "../src/agent-session/acpmux/richClipboard";
import { SandboxTab, runSandbox } from "../src/agent-session/acpmux/sandboxRun";
import {
  forgetWorktreeSetup,
  rememberWorktreeSetup,
  startedWorktreeSetup,
  subscribeWorktreeSetups,
  worktreeSetupsVersion,
} from "../src/agent-session/acpmux/worktreeSetupStore";
import { ChiefTranscript } from "../src/chief-web/transcript";
import { ChiefWorkStore } from "../src/pages/home-channels/ChiefWorkStore";
import type { PageClient } from "../src/pages/shared/pageClient";

async function flushMicrotasks(turns = 8): Promise<void> {
  for (let i = 0; i < turns; i += 1) await Promise.resolve();
}

afterEach(() => {
  configureLiveLineTokens({ [LIVE_LINE_TOKENS_KEY]: "off" });
  configureStreamingStyle({ [STREAMING_STYLE_KEY]: "words" });
  forgetWorktreeSetup("/tmp/wt-123");
});

describe("Wave 123 120Hz perf regressions", () => {
  test("ChiefTranscript updates streaming tokens without notifying topology listeners or allocating Set/keys", () => {
    const transcript = new ChiefTranscript();
    const committed: AcpmuxRow[] = [{ id: "u1", kind: "user", text: "hi" } as AcpmuxRow];
    const live1: AcpmuxRow[] = [{ id: "a1", kind: "assistant", text: "he", streaming: true } as AcpmuxRow];
    const live2: AcpmuxRow[] = [{ id: "a1", kind: "assistant", text: "hello", streaming: true } as AcpmuxRow];
    const live3: AcpmuxRow[] = [{ id: "a1", kind: "assistant", text: "hello!", streaming: false } as AcpmuxRow];

    let topologyCalls = 0;
    const rowCalls: string[] = [];
    const unsubTop = transcript.subscribe(() => {
      topologyCalls += 1;
    });
    const unsubRow = transcript.subscribeRow("a1", () => {
      rowCalls.push((transcript.row("a1") as { text?: string } | undefined)?.text ?? "gone");
    });
    try {
      transcript.update(committed, live1);
      expect(topologyCalls).toBe(1);
      expect(transcript.snapshot().working).toBe(true);
      expect(rowCalls).toEqual(["he"]);

      // Token-only update: same id + streaming flag -> zero topology notification
      transcript.update(committed, live2);
      expect(topologyCalls).toBe(1);
      expect(rowCalls).toEqual(["he", "hello"]);

      // Streaming finishes -> topology updates working=false and row notifies
      transcript.update(committed, live3);
      expect(topologyCalls).toBe(2);
      expect(transcript.snapshot().working).toBe(false);
      expect(rowCalls).toEqual(["he", "hello", "hello!"]);

      // Row leaves live list -> notifies subscriber once with undefined
      transcript.update(committed, []);
      expect(topologyCalls).toBe(3);
      expect(rowCalls).toEqual(["he", "hello", "hello!", "gone"]);
    } finally {
      unsubTop();
      unsubRow();
    }
  });

  test("SandboxTab and runSandbox parse receipts without flatMap/spreads and handle empty state objects", async () => {
    const res = await runSandbox(
      async () => ({
        receipt: {
          status: "ok",
          exitCode: 0,
          timedOut: false,
          reply: "done",
          timings: { totalMs: 1200, bootMs: 300 },
          cost: { vmSeconds: 12, estimateUsd: 0.02 },
          artifacts: [{ name: "out.txt", sizeBytes: 42 }, null, { name: "log.txt" }],
        },
      }),
      "run task",
      "claude",
      "k1",
    );
    expect(res.state).toBe("done");
    if (res.state === "done") {
      expect(res.receipt.artifacts).toEqual([{ name: "out.txt", sizeBytes: 42 }, { name: "log.txt" }]);
      expect(res.receipt.timings).toEqual({ totalMs: 1200, bootMs: 300 });
      expect(res.receipt.cost).toEqual({ vmSeconds: 12, estimateUsd: 0.02 });
    }

    const tab = new SandboxTab(
      async () => ({}),
      () => {},
    );
    let emits = 0;
    const stop = tab.subscribe(() => {
      emits += 1;
    });
    try {
      await tab.read();
      expect(tab.host).toEqual({ kind: "none" });
      expect(emits).toBe(1);
    } finally {
      stop();
    }
  });

  test("richClipboard escapes HTML via switch and filters copyHref", () => {
    const html = markdownHtml(
      'Use `<script>&"x"</script>` and [ok](https://example.com) and [bad](javascript:alert(1))',
    );
    expect(html).toContain("&lt;script&gt;&amp;&quot;x&quot;&lt;/script&gt;");
    expect(html).toContain('href="https://example.com/"');
    expect(html).not.toContain("javascript:");
    expect(copyHref("mailto:test@example.com")).toBe("mailto:test@example.com");
    expect(copyHref("javascript:void(0)")).toBeUndefined();
  });

  test("ChiefWorkStore, liveLineTokens, streamingStyle, and worktreeSetupStore COW notifications", async () => {
    const fakeClient = {
      call: async () => ({ tasks: [] }),
    } as unknown as PageClient;
    const store = new ChiefWorkStore(fakeClient);
    let workEmits = 0;
    const stopWork = store.subscribe(() => {
      workEmits += 1;
    });
    try {
      store.select("chief-1");
      await flushMicrotasks();
      expect(workEmits).toBeGreaterThanOrEqual(2);
      expect(store.getSnapshot().loading).toBe(false);
    } finally {
      stopWork();
    }

    configureLiveLineTokens({ [LIVE_LINE_TOKENS_KEY]: "split" });
    configureStreamingStyle({ [STREAMING_STYLE_KEY]: "lines" });
    expect(streamingStyle()).toBe("lines");
    expect(lineEdge("abc\ndef", 5, false, 0)).toBe(4);

    let wtEmits = 0;
    const stopWt = subscribeWorktreeSetups(() => {
      wtEmits += 1;
    });
    try {
      const v0 = worktreeSetupsVersion();
      const started = rememberWorktreeSetup("/tmp/wt-123", { state: "running", port: 3000 });
      expect(started).toEqual({ state: "running", port: 3000 });
      expect(startedWorktreeSetup("/tmp/wt-123")).toEqual({ state: "running", port: 3000 });
      expect(worktreeSetupsVersion()).toBe(v0 + 1);
      expect(wtEmits).toBe(1);
    } finally {
      stopWt();
    }
  });
});
