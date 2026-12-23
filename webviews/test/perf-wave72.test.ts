import { describe, expect, test } from "bun:test";
import { LiveBook, liveReply, tail } from "../src/pages/home-channels/live";
import {
  cloudProviderForFamily,
  endpointPresetId,
  providerById,
  providerCatalog,
  providerForFamily,
  regionForUrl,
  searchProviders,
} from "../src/pages/settings/providerCatalog";
import {
  inboxCounts,
  inboxNotice,
  inboxText,
  joinNotices,
  type InboxNotice,
} from "../src/agent-session/acpmux/conversation/inboxNotice";
import { buildProviderStacks, descriptorForConnection } from "../src/pages/settings/components/modelStacks";
import { memberHost, parseOneTab } from "../src/pages/stash/model";
import type { HomeLiveFrame } from "../src/pages/home-channels/types";
import type { ModelConnection, ProviderAccount } from "../src/pages/settings/ops";
import type { StashMember } from "../src/pages/stash/types";

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("perf-wave72: pages/home-channels/live", () => {
  test("LiveBook ended Set enforces exact FIFO ENDED_LIMIT=512 eviction, rowsWritten, and liveReply ordering", () => {
    const book = new LiveBook();
    // End 515 runs: the oldest 3 (run-0, run-1, run-2) should be evicted while run-3..run-514 stay dropped.
    for (let i = 0; i < 515; i += 1) {
      book.end("conv-1", "chief", `run-${i}`);
    }
    const frames: HomeLiveFrame[] = [
      {
        type: "step.delta",
        conversation: "conv-1",
        author: "chief",
        run: "run-0",
        step: "talk:0",
        kind: "talk",
        seq: 0,
        text: "evicted-ok",
      },
      {
        type: "step.delta",
        conversation: "conv-1",
        author: "chief",
        run: "run-3",
        step: "talk:0",
        kind: "talk",
        seq: 0,
        text: "dropped",
      },
      {
        type: "step.delta",
        conversation: "conv-1",
        author: "chief",
        run: "run-active",
        step: "talk:1",
        kind: "talk",
        seq: 0,
        text: "second",
      },
      {
        type: "step.delta",
        conversation: "conv-1",
        author: "chief",
        run: "run-active",
        step: "talk:0",
        kind: "talk",
        seq: 0,
        text: "first",
        final: true,
      },
    ];
    book.apply(frames);
    expect(book.get("conv-1", "chief", "run-0")?.steps[0]?.text).toBe("evicted-ok");
    expect(book.get("conv-1", "chief", "run-3")).toBeUndefined();
    const active = book.get("conv-1", "chief", "run-active");
    expect(liveReply(active)).toBe("first\n\nsecond");
    expect(book.inConversation("conv-1").length).toBe(2);

    book.rowsWritten("conv-1", "chief", "run-active", ["talk:0", "talk:1"]);
    // Only ended step talk:0 is removed; non-ended talk:1 stays.
    expect(book.get("conv-1", "chief", "run-active")?.steps.map((s) => s.step)).toEqual(["talk:1"]);
    expect(tail("hello   world\t\tfrom   live", 10)).toBe("…from live");
  });
});

describe("perf-wave72: pages/settings/providerCatalog", () => {
  test("indexed providerById, providerForFamily, endpointPresetId, regionForUrl, and searchProviders match full scan", () => {
    for (const provider of providerCatalog) {
      expect(providerById(provider.id)).toBe(provider);
      expect(providerForFamily(provider.id)).toBe(provider);
      for (const alias of provider.aliases ?? []) {
        const expected =
          providerCatalog.find((p) => p.id === alias) ?? providerCatalog.find((p) => p.aliases?.includes(alias));
        expect(providerForFamily(alias)).toBe(expected);
      }
      if (provider.regions) {
        for (const region of provider.regions) {
          expect(regionForUrl(provider, `${region.baseUrl}///`)).toBe(region);
          if (region.legacyBaseUrl) {
            expect(regionForUrl(provider, `${region.legacyBaseUrl}/`)).toBe(region);
          }
        }
      }
    }
    expect(cloudProviderForFamily("x-ai")).toBe("xai");
    const strip = (u: string) => u.replace(/\/+$/, "");
    for (const provider of providerCatalog) {
      if (provider.kind === "openai-endpoint" && provider.baseUrl) {
        const testUrl = `${provider.baseUrl}/`;
        const href = new URL(testUrl).href;
        const expected =
          providerCatalog.find(
            (candidate) =>
              candidate.kind === "openai-endpoint" &&
              candidate.baseUrl &&
              (strip(candidate.baseUrl) === strip(href) || Boolean(regionForUrl(candidate, href))),
          )?.id ?? "endpoint";
        expect(endpointPresetId({ kind: "openai-endpoint", baseUrl: testUrl })).toBe(expected);
      }
    }
    expect(
      endpointPresetId({
        kind: "openai-endpoint",
        baseUrl: "https://api.cloudflare.com/client/v4/accounts/0123456789abcdef0123456789abcdef/ai/v1/",
      }),
    ).toBe("cloudflare");

    expect(searchProviders("").length).toBe(providerCatalog.length);
    const openaiHits = searchProviders("openai api").map((p) => p.id);
    expect(openaiHits).toContain("openai");
    const multiTerm = searchProviders("anthropic claude").map((p) => p.id);
    expect(multiTerm).toContain("anthropic");
  });
});

describe("perf-wave72: conversation/inboxNotice", () => {
  test("joinNotices, inboxCounts, inboxText, and previewFromText/previewLineBlocks match O(N^2) semantics", () => {
    const text = [
      "[inbox] 2 new messages",
      "- [blocker] 1 new in chat from alice: Need sign-off (thread t-1)",
      "- 2 new in chat from bob: All checks green (thread t-2)",
    ].join("\n");
    const n1 = inboxNotice(text, {
      threads: [
        { threadId: "t-1", label: "chat", from: ["alice"], new: 1, promptIds: ["p1"] },
        { threadId: "t-2", label: "chat", from: ["bob"], new: 2, promptIds: ["p2", "p3"] },
      ],
    });
    expect(n1?.threads[0]?.blocker).toBe(true);
    expect(n1?.threads[0]?.preview).toBe("Need sign-off");
    expect(n1?.threads[1]?.blocker).toBe(false);
    expect(n1?.threads[1]?.preview).toBe("All checks green");

    const n2: InboxNotice = {
      threads: [
        {
          threadId: "t-1",
          label: "chat",
          from: ["alice", "carol", "dave", "eve", "frank", "grace"],
          count: 3,
          preview: "Follow-up",
          blocker: false,
          promptIds: ["p4"],
        },
        {
          threadId: "t-3",
          label: "ops",
          from: ["heidi"],
          count: 1,
          preview: "New thread",
          blocker: false,
          promptIds: ["p5"],
        },
      ],
    };
    const joined = joinNotices(n1!, n2);
    expect(joined.threads.map((t) => t.threadId)).toEqual(["t-1", "t-2", "t-3"]);
    expect(joined.threads[0]?.from).toEqual(["alice", "carol", "dave", "eve", "frank", "grace"]);
    expect(joined.threads[0]?.count).toBe(4);
    expect(joined.threads[0]?.blocker).toBe(true);
    expect(inboxCounts(joined)).toEqual({
      messages: 7,
      senders: ["alice", "carol", "dave", "eve", "frank", "grace", "bob", "heidi"],
    });
    expect(inboxText(joined)).toContain("Follow-up");
    expect(inboxText(joined)).toContain("New thread");
  });
});

describe("perf-wave72: pages/settings/components/modelStacks", () => {
  test("buildProviderStacks matches exact ID first, then structural builtin/openrouter without stealing", () => {
    const connections: ModelConnection[] = [
      {
        id: "claude-main",
        kind: "claude-login",
        provider: "anthropic",
        label: "Claude Main",
        families: ["claude"],
        signedIn: true,
        enabled: true,
        defaultFor: [],
      },
      {
        id: "claude-exact",
        kind: "claude-login",
        provider: "anthropic",
        label: "Claude Exact",
        families: ["claude"],
        signedIn: true,
        enabled: true,
        defaultFor: [],
      },
      {
        id: "or-key-1",
        kind: "api-key",
        provider: "openrouter",
        label: "OR Key",
        families: ["openrouter"],
        signedIn: true,
        enabled: true,
        defaultFor: [],
      },
    ] as unknown as ModelConnection[];

    const accounts: ProviderAccount[] = [
      {
        id: "claude-exact",
        family: "claude",
        builtin: true,
        signedIn: true,
        enabled: true,
        email: "exact@example.com",
      },
      {
        id: "claude-other-builtin",
        family: "claude",
        builtin: true,
        signedIn: true,
        enabled: true,
        email: "main@example.com",
      },
      { id: "or-shadow", family: "openrouter", key: true, signedIn: true, enabled: true },
    ] as unknown as ProviderAccount[];

    const stacks = buildProviderStacks(connections, accounts);
    const claudeStack = stacks.find((s) => s.id === "claude");
    expect(claudeStack?.items.length).toBe(2);
    const matchedIds = claudeStack?.items.map((i) =>
      i.kind === "connection" ? `${i.connection.id}->${i.harnessAccount?.id}` : i.account.id,
    );
    expect(matchedIds).toEqual(["claude-main->claude-other-builtin", "claude-exact->claude-exact"]);
    expect(
      descriptorForConnection({
        id: "native-gem",
        kind: "native-login",
        label: "Gemini CLI",
        families: [],
      } as unknown as ModelConnection).id,
    ).toBe("antigravity");
  });
});

describe("perf-wave72: pages/stash/model", () => {
  test("parseOneTab UTF-8 boundary capping matches TextEncoder across 150 randomized Unicode and surrogate strings", () => {
    const enc = new TextEncoder();
    function refCapped(title: string, max = 1024): string {
      if (title.length * 3 <= max || enc.encode(title).length <= max) return title;
      let bytes = 0;
      let out = "";
      for (const char of title) {
        bytes += enc.encode(char).length;
        if (bytes > max) break;
        out += char;
      }
      return out;
    }
    const rand = mulberry32(0x72f1);
    const atoms = ["a", "Z", "é", "中", "🚀", "\ud800", "\udc00", "Ω", " "];
    for (let trial = 0; trial < 150; trial += 1) {
      const len = 340 + Math.floor(rand() * 300);
      let title = "";
      for (let i = 0; i < len; i += 1) title += atoms[Math.floor(rand() * atoms.length)]!;
      const trimmedTitle = title.trim();
      const parsed = parseOneTab(`https://example.com/${trial} | ${trimmedTitle}`);
      expect(parsed[0]?.tabs[0]?.title ?? "").toBe(refCapped(trimmedTitle, 1024));
    }
  });

  test("memberHost fast path matches new URL(url).host across canonical and tricky URLs", () => {
    function refHost(url: string): string | undefined {
      try {
        return new URL(url).host || undefined;
      } catch {
        return undefined;
      }
    }
    const urls = [
      "https://github.com/org/repo/pull/123",
      "http://example.org/path?x=1#top",
      "https://sub-1.docs.example.co.uk/a/b",
      "https://localhost/test",
      "http://localhost:3000/app",
      "https://example.com:443/default-port",
      "http://example.com:80/default-port",
      "https://Example.COM/Upper",
      "https://user:pass@example.com/auth",
      "http://127.0.0.1/ip",
      "http://127.1/short-ip",
      "http://0x7f000001/hex-ip",
      "http://0177.0.0.1/octal-ip",
      "http://[::1]:8080/ipv6",
      "https://example.com./trailing-dot",
      "https://a..b/double-dot",
      "https://xn--bcher-kva.example/punycode",
      "https://example.com\\backslash",
      "file:///tmp/local.html",
      "about:blank",
      "not a url",
    ];
    for (const url of urls) {
      const member = { id: "m1", kind: "page", url } as unknown as StashMember;
      expect(memberHost(member)).toBe(refHost(url));
    }
  });
});
