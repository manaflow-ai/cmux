import { describe, expect, test } from "bun:test";
import { readAutoSizeWarning } from "../src/agent-session/acpmux/autosize/autoSizeWarningModel";
import {
  eligibleChatAccounts,
  mergePickerAccounts,
  readChatAccounts,
  signInName,
} from "../src/agent-session/acpmux/chatAccounts";
import { clockTime, nextRate, pairCaptions } from "../src/agent-session/acpmux/chips/videoPlaybackModel";
import { cloudPlanTeamRefusal, isPersonalTeamId } from "../src/agent-session/acpmux/cloudPlanTeams";
import { base64, imageSize } from "../src/agent-session/acpmux/composer/imageWork";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { PickerCatalog } from "../src/agent-session/acpmux/modelCatalogData";
import { listedNoDefault, newTabChipSnapshot, newTabStart } from "../src/agent-session/acpmux/newtab/chipDefaults";
import type { ScreenAgent } from "../src/agent-session/acpmux/newtab/screenModel";
import {
  boundFamilyRoutes,
  harnessAuthStates,
  listedHarnessesKey,
  signedOutHarnesses,
} from "../src/agent-session/acpmux/signIn";
import { chatTools, toolApplied } from "../src/agent-session/acpmux/summary/chatTools";

describe("wave58b: chatAccounts", () => {
  test("signInName handles trimming, launcher exclusions, nested/multiline parens, and edge cases", () => {
    expect(signInName(undefined)).toBeUndefined();
    expect(signInName("")).toBeUndefined();
    expect(signInName("   \t\n  ")).toBeUndefined();
    expect(signInName("No sign-in found")).toBeUndefined();
    expect(signInName("  NO SIGN-IN ")).toBeUndefined();
    expect(signInName("Claude Code (sr2 claude)")).toBeUndefined();
    expect(signInName("Pool (sr claude proxy)  ")).toBeUndefined();
    expect(signInName("Claude subscription (keychain)")).toBe("Claude subscription");
    expect(signInName("  Codex login (file)  ")).toBe("Codex login");
    expect(signInName("OpenAI API key")).toBe("OpenAI API key");
    expect(signInName("(only parens)")).toBe("(only parens)");
    expect(signInName("foo (bar) (baz)")).toBe("foo");
    expect(signInName("foo\nbar (baz)")).toBe("foo\nbar");
    expect(signInName("foo\n (baz)")).toBe("foo");
    expect(signInName("foo (bar\nbaz)")).toBe("foo (bar\nbaz)");
    expect(signInName("foo\u00a0(baz)")).toBe("foo");
    expect(signInName("no sign-i")).toBe("no sign-i");
  });

  test("readChatAccounts parses routes, builtins, bindings, active overrides, and malformed payloads", () => {
    expect(readChatAccounts(null)).toEqual({ accounts: [], unread: true });
    expect(readChatAccounts(undefined, "  claude  ")).toEqual({ accounts: [], family: "claude", unread: true });
    expect(readChatAccounts({ family: "claude" })).toEqual({ accounts: [], family: "claude", unread: true });

    const parsed = readChatAccounts(
      {
        builtins: {
          claude: { email: "  user@example.com ", signedIn: true, enabled: true, plan: " max " },
          ignored: {},
        },
        bindings: { families: { claude: "claude-login" }, global: "route-global" },
        routes: [
          null,
          { id: 42 },
          { id: "claude-login", kind: "claude-login", email: "cli@example.com", plan: "pro" },
          { id: "antigravity-login", kind: "antigravity-login", signedIn: true },
          { id: "custom-builtin", builtin: true, families: ["gemini"], email: "g@example.com" },
          {
            id: "route-1",
            name: "Work",
            kind: "direct-subscription",
            families: ["claude"],
            email: "  work@example.com ",
            signedIn: true,
            enabled: true,
            plan: " team ",
          },
          { id: "route-disabled", name: "Disabled", kind: "direct-api-key", families: ["claude"], enabled: false },
          { id: "route-codex", name: "Codex Plan", kind: "chatgpt-plan", enabled: true },
          { id: "route-excluded", name: "Excluded", kind: "direct-subscription", serves: false, enabled: true },
          { id: "route-global", name: "", kind: "direct-api-key", families: ["*"], enabled: true },
        ],
      },
      "claude",
    );

    expect(parsed.family).toBe("claude");
    expect(parsed.active).toBe("route-global");
    expect(parsed.scope).toBe("global");
    expect(parsed.unread).toBeUndefined();
    expect(parsed.ids).toEqual([
      "claude-login",
      "antigravity-login",
      "custom-builtin",
      "route-1",
      "route-disabled",
      "route-codex",
      "route-excluded",
      "route-global",
    ]);
    expect(parsed.builtins).toEqual({
      claude: { email: "cli@example.com", signedIn: true, enabled: true, plan: "pro" },
      antigravity: { signedIn: true },
      gemini: { email: "g@example.com" },
    });
    expect(parsed.accounts).toEqual([
      {
        id: "route-1",
        name: "Work",
        kind: "direct-subscription",
        enabled: true,
        signedIn: true,
        email: "work@example.com",
        plan: "team",
      },
      {
        id: "route-global",
        name: "route-global",
        kind: "direct-api-key",
        enabled: true,
      },
    ]);

    expect(eligibleChatAccounts(parsed).map((a) => a.id)).toEqual(["route-1", "route-global"]);
    expect(eligibleChatAccounts(undefined)).toEqual([]);

    const merged = mergePickerAccounts({
      list: parsed,
      scope: "claude",
      accountEmails: { "route-global": "  global@example.com " },
      builtinEmail: "fallback@example.com",
      builtinSignedIn: true,
      includeBuiltin: true,
    });
    expect(merged.length).toBe(3);
    expect(merged[0]!.primary.email).toBe("cli@example.com");
    expect(merged[2]!.primary.email).toBe("global@example.com");
  });
});

describe("wave58b: imageWork", () => {
  test("base64 matches reference chunked btoa across lengths and byte patterns", () => {
    const refBase64 = (bytes: Uint8Array): string => {
      let binary = "";
      for (let at = 0; at < bytes.length; at += 0x8000) {
        binary += String.fromCharCode(...bytes.subarray(at, at + 0x8000));
      }
      return btoa(binary);
    };

    for (const size of [0, 1, 2, 3, 4, 15, 16, 17, 255, 1024, 32767, 32768, 32769, 65536]) {
      const bytes = new Uint8Array(size);
      for (let i = 0; i < size; i += 1) bytes[i] = (i * 73 + 19) & 0xff;
      expect(base64(bytes)).toBe(refBase64(bytes));
    }
  });

  test("imageSize reads PNG, GIF, WebP (VP8X/VP8L/VP8), JPEG, truncated, and unknown headers", async () => {
    const png = new Uint8Array(24);
    png.set([
      0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52, 0, 0, 0x07, 0x80, 0, 0, 0x04,
      0x38,
    ]);
    expect(await imageSize(new Blob([png]))).toEqual({ known: true, width: 1920, height: 1080 });
    expect(await imageSize(new Blob([png.slice(0, 12)]))).toEqual({ known: true });

    const gif = new Uint8Array([0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x40, 0x01, 0xf0, 0x00]);
    expect(await imageSize(new Blob([gif]))).toEqual({ known: true, width: 320, height: 240 });
    expect(await imageSize(new Blob([gif.slice(0, 6)]))).toEqual({ known: true });

    const vp8x = new Uint8Array(30);
    vp8x.set([0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x58]);
    vp8x[24] = 0x1f;
    vp8x[25] = 0x01;
    vp8x[27] = 0xef;
    vp8x[28] = 0x00;
    expect(await imageSize(new Blob([vp8x]))).toEqual({ known: true, width: 288, height: 240 });

    const vp8l = new Uint8Array(25);
    vp8l.set([0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x4c]);
    vp8l[21] = 0xff;
    vp8l[22] = 0x00;
    vp8l[23] = 0x04;
    expect(await imageSize(new Blob([vp8l]))).toEqual({ known: true, width: 256, height: 17 });

    const vp8 = new Uint8Array(30);
    vp8.set([0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x20]);
    vp8[26] = 0x80;
    vp8[27] = 0x02;
    vp8[28] = 0xe0;
    vp8[29] = 0x01;
    expect(await imageSize(new Blob([vp8]))).toEqual({ known: true, width: 640, height: 480 });

    const jpeg = new Uint8Array([0xff, 0xd8, 0xff, 0xc0, 0x00, 0x11, 0x08, 0x01, 0xe0, 0x02, 0x80]);
    expect(await imageSize(new Blob([jpeg]))).toEqual({ known: true, width: 640, height: 480 });

    expect(await imageSize(new Blob([new Uint8Array([1, 2, 3, 4])]))).toBeUndefined();
    expect(await imageSize(new Blob([new Uint8Array(0)]))).toBeUndefined();
  });
});

describe("wave58b: videoPlaybackModel", () => {
  test("nextRate handles all boundaries including NaN and Infinity", () => {
    expect(nextRate(0.25, -1)).toBe(0.5);
    expect(nextRate(0.5, 1)).toBe(1);
    expect(nextRate(1, 1)).toBe(2);
    expect(nextRate(2, 1)).toBe(2);
    expect(nextRate(2, -1)).toBe(1);
    expect(nextRate(1, -1)).toBe(0.5);
    expect(nextRate(5, -1)).toBe(1);
    expect(nextRate(Number.NaN, -1)).toBe(1);
    expect(nextRate(Number.POSITIVE_INFINITY, -1)).toBe(1);
  });

  test("clockTime formats tenths accurately across minute and hour boundaries", () => {
    expect(clockTime(-1)).toBe("0:00.0");
    expect(clockTime(Number.NaN)).toBe("0:00.0");
    expect(clockTime(0)).toBe("0:00.0");
    expect(clockTime(9.95)).toBe("0:09.9");
    expect(clockTime(10)).toBe("0:10.0");
    expect(clockTime(61.2)).toBe("1:01.2");
    expect(clockTime(3661.9)).toBe("61:01.9");
  });

  test("pairCaptions extracts filenames without query/hash/trailing slashes and detects before/after pairs", () => {
    const names = { before: "Before", after: "After" };
    expect(
      pairCaptions(
        [
          { src: "https://example.com/a/b/clip-one.mp4?token=1#t=2", alt: "" },
          { src: "https://example.com/a/b/clip-two.mp4/#t=3?x=1", alt: "" },
        ],
        names,
      ),
    ).toEqual(["clip-one.mp4", "clip-two.mp4"]);
    expect(
      pairCaptions(
        [
          { src: "/demo/before-fix.mp4", alt: "" },
          { src: "/demo/after-fix.mp4", alt: "" },
        ],
        names,
      ),
    ).toEqual(["Before", "After"]);
    expect(
      pairCaptions(
        [
          { src: "///?q=1", alt: "" },
          { src: "plain.mp4", alt: "" },
        ],
        names,
      ),
    ).toEqual(["///?q=1", "plain.mp4"]);
    expect(
      pairCaptions(
        [
          { src: "/before.mp4", alt: "First" },
          { src: "/after.mp4", alt: "", label: "Second" },
        ],
        names,
      ),
    ).toEqual(["First", "Second"]);
  });
});

describe("wave58b: signIn", () => {
  test("boundFamilyRoutes resolves signed-in routes, family bindings, and global bindings accurately", () => {
    expect([...boundFamilyRoutes(null)]).toEqual([]);
    expect([...boundFamilyRoutes({ routes: [] })]).toEqual([]);
    const result = boundFamilyRoutes({
      routes: [
        null,
        { id: "r1", enabled: true, signedIn: true, families: ["claude", "", 123, "codex"] },
        { id: "r2", enabled: true, signedIn: false, families: ["gemini"] },
        { id: "r3", enabled: false, signedIn: true, families: ["grok"] },
        { id: "r4", enabled: true, families: ["cursor"] },
        { id: "r4", enabled: true, families: ["opencode"] },
      ],
      bindings: {
        families: { boundA: "r4", ignoredB: "r2", ignoredC: "r3", bad: 99 },
        global: "r4",
      },
    });
    expect([...result].sort()).toEqual(["boundA", "claude", "codex", "opencode"]);
  });

  test("signedOutHarnesses, harnessAuthStates, and listedHarnessesKey", () => {
    const rows = [
      null,
      { id: "claude", auth: "signedOut", login: "claude login" },
      { id: "codex", auth: "expired" },
      { id: "gemini", auth: "signedIn", login: "gemini" },
      { id: "grok", auth: "unknown" },
      { id: "invalid", auth: "other" },
    ];
    expect(signedOutHarnesses(rows)).toEqual({ claude: "claude login", codex: "" });
    expect(harnessAuthStates(rows)).toEqual({
      claude: "signedOut",
      codex: "expired",
      gemini: "signedIn",
      grok: "unknown",
    });
    expect(listedHarnessesKey({ harnesses: [] })).toBe("");
    expect(
      listedHarnessesKey({
        harnesses: [
          { id: "b", acpmuxHarness: "codex", models: ["m1"] },
          { id: "a", acpmuxHarness: "claude", models: ["m1"] },
          { id: "dup", acpmuxHarness: "claude", models: ["m2"] },
          { id: "empty", models: [] },
          { id: "solo", models: ["m3"] },
        ],
      }),
    ).toBe("claude codex solo");
  });
});

describe("wave58b: autoSizeWarningModel", () => {
  test("readAutoSizeWarning validates payloads and rejects malformed entries", () => {
    expect(readAutoSizeWarning(null)).toBeUndefined();
    expect(readAutoSizeWarning([])).toBeUndefined();
    expect(readAutoSizeWarning({ command: "   ", text: "warn", short: ["disk"] })).toBeUndefined();
    expect(readAutoSizeWarning({ command: "\u00a0", text: "warn", short: ["disk"] })).toBeUndefined();
    expect(readAutoSizeWarning({ command: "build", text: "warn", short: [] })).toBeUndefined();
    expect(readAutoSizeWarning({ command: "build", text: "warn", short: ["disk", "cpu"] })).toBeUndefined();
    expect(readAutoSizeWarning({ command: "build", text: "warn", short: ["disk"], project: "other" })).toBeUndefined();
    expect(readAutoSizeWarning({ command: "build", text: "warn", short: ["disk"], needsDisk: 0 })).toBeUndefined();
    expect(
      readAutoSizeWarning({ command: "build", text: "warn", short: ["disk"], needsMemory: Number.NaN }),
    ).toBeUndefined();
    expect(
      readAutoSizeWarning({
        command: "cargo build --release",
        project: "rustc",
        short: ["disk", "memory"],
        needsDisk: 20,
        needsMemory: 8,
        text: "Needs more resources",
      }),
    ).toEqual({
      command: "cargo build --release",
      project: "rustc",
      short: ["disk", "memory"],
      needsDisk: 20,
      needsMemory: 8,
      text: "Needs more resources",
    });
  });
});

describe("wave58b: chipDefaults", () => {
  const agents: ScreenAgent[] = [
    { id: "claude", name: "Claude" },
    { id: "codex", name: "Codex" },
  ] as ScreenAgent[];

  test("listedNoDefault detects no-default catalogs ignoring folder entries", () => {
    expect(listedNoDefault([])).toBe(false);
    expect(
      listedNoDefault([{ id: "f", folder: "/demo/repo", models: [] }] as unknown as AcpmuxSnapshot["catalog"]),
    ).toBe(false);
    expect(
      listedNoDefault([
        { id: "a", noDefault: true, models: [] },
        { id: "f", folder: "/demo/repo", models: [] },
      ] as unknown as AcpmuxSnapshot["catalog"]),
    ).toBe(true);
    expect(
      listedNoDefault([
        { id: "a", noDefault: true, models: [] },
        { id: "b", noDefault: false, models: [] },
      ] as unknown as AcpmuxSnapshot["catalog"]),
    ).toBe(false);
  });

  test("newTabStart and newTabChipSnapshot preserve catalog identity when unchanged and append missing default model", () => {
    const catalog = [
      { id: "claude", name: "Claude", models: [{ id: "opus", name: "Opus" }] },
      { id: "codex", name: "Codex", models: [] },
    ] as unknown as AcpmuxSnapshot["catalog"];
    const snap = {
      summary: { sessionId: "", turnCount: 0, harness: "claude", model: "default" },
      catalog,
      rows: [],
    } as unknown as AcpmuxSnapshot;
    const picker = {
      harnesses: [
        { id: "claude", acpmuxHarness: "claude", defaultModel: "opus", models: [{ id: "opus", name: "Opus" }] },
        { id: "codex", acpmuxHarness: "codex", defaultModel: "gpt-5", models: [{ id: "gpt-5", name: "GPT-5" }] },
      ],
    } as unknown as PickerCatalog;

    const same = newTabChipSnapshot(snap, picker);
    expect(same.summary?.model).toBe("opus");
    expect(same.catalog).toBe(catalog);

    const codexSnap = {
      summary: { sessionId: "", turnCount: 0, harness: "codex", model: "default" },
      catalog,
      rows: [],
    } as unknown as AcpmuxSnapshot;
    const updated = newTabChipSnapshot(codexSnap, picker);
    expect(updated.summary?.model).toBe("gpt-5");
    expect(updated.catalog).not.toBe(catalog);
    expect(updated.catalog[1]!.models).toEqual([{ id: "gpt-5", name: "GPT-5" }]);

    const started = newTabStart(
      { catalog, rows: [] } as unknown as AcpmuxSnapshot,
      agents,
      undefined,
      "/demo/repo",
      { harness: "claude", model: "opus" },
      true,
    );
    expect(started.harness).toBe("claude");
    expect(started.snapshot.summary?.harness).toBe("claude");
  });
});

describe("wave58b: cloudPlanTeams", () => {
  test("isPersonalTeamId and cloudPlanTeamRefusal handle edge cases and blank names", () => {
    expect(isPersonalTeamId("team_0123456789abcdef0123")).toBe(true);
    expect(isPersonalTeamId("team_0123456789ABCDEF0123")).toBe(false);
    expect(isPersonalTeamId("team_0123456789abcdef012")).toBe(false);
    expect(isPersonalTeamId("org_0123456789abcdef0123")).toBe(false);

    expect(cloudPlanTeamRefusal(null)).toBeUndefined();
    expect(
      cloudPlanTeamRefusal({
        team: "team_0123456789abcdef0123",
        teams: [{ id: "team_0123456789abcdef0123", name: "Personal" }],
      }),
    ).toBeUndefined();
    expect(
      cloudPlanTeamRefusal({
        team: "org_sample",
        teams: [
          { id: "org_sample", name: "   " },
          { id: "org_sample", name: "  Sample Org  " },
          { id: "team_0123456789abcdef0123", name: "  " },
          { id: "team_0123456789abcdef0123", name: " Personal " },
        ],
      }),
    ).toEqual({
      team: "Sample Org",
      switchTo: { id: "team_0123456789abcdef0123", name: "Personal" },
    });
    expect(
      cloudPlanTeamRefusal({
        team: "org_sample",
        canSwitch: false,
        teams: [
          { id: "org_sample", name: "Sample Org" },
          { id: "team_0123456789abcdef0123", name: "Personal" },
        ],
      }),
    ).toEqual({ team: "Sample Org" });
  });
});

describe("wave58b: chatTools", () => {
  test("chatTools filters malformed rows and normalizes valid entries; toolApplied handles variants", () => {
    expect(chatTools(undefined)).toBeUndefined();
    expect(chatTools("not-an-array")).toBeUndefined();
    expect(
      chatTools([
        null,
        123,
        { id: "", kind: "mcp" },
        { id: "bad:1", kind: "unknown" },
        { id: "cmux:browser", kind: "cmux" },
        { id: "mcp:docs", name: "", kind: "mcp", source: 42, enabled: false, canToggle: true },
        { id: "plugin:lint", name: "Lint", kind: "plugin", source: "claude", enabled: true, canToggle: "yes" },
        { id: "skill:review", name: "Review", kind: "skill", source: "codex" },
      ]),
    ).toEqual([
      { id: "cmux:browser", name: "cmux:browser", kind: "cmux", source: "", enabled: true, canToggle: false },
      { id: "mcp:docs", name: "mcp:docs", kind: "mcp", source: "", enabled: false, canToggle: true },
      { id: "plugin:lint", name: "Lint", kind: "plugin", source: "claude", enabled: true, canToggle: false },
      { id: "skill:review", name: "Review", kind: "skill", source: "codex", enabled: true, canToggle: false },
    ]);

    expect(toolApplied("afterTurn")).toBe("afterTurn");
    expect(toolApplied("nextStart")).toBe("nextStart");
    expect(toolApplied("now")).toBe("now");
    expect(toolApplied("other")).toBe("now");
    expect(toolApplied(undefined)).toBe("now");
  });
});
