import { createHash } from "node:crypto";
import { describe, expect, test } from "bun:test";
import { dataUrlSha256, sha256Hex } from "../src/agent-session/acpmux/conversation/sha256";
import {
  addSplit,
  antigravityOutputTokens,
  antigravityTokenSplit,
  antigravityTurnUsage,
  cachedTokens,
  callTokenSplit,
  maxSplit,
  NO_TOKENS,
  resultTokenSplit,
  uncachedTokens,
} from "../src/agent-session/acpmux/tokenSplit";
import {
  bareSender,
  hostTokenVerified,
  provenanceAuthenticated,
  relayAddress,
  senderName,
  senderRecord,
  senderUnverified,
} from "../src/agent-session/acpmux/conversation/senderIdentity";
import { cliOnlyCommand, commandWaitsForTurn } from "../src/agent-session/acpmux/cliOnlyCommands";
import {
  commandPlace,
  dropHandedCloudStart,
  HANDED_CLOUD_START_TTL_MS,
  handCloudStart,
  receiveHandedCloudStart,
  takeHandedCloudStart,
  type HandoffStore,
} from "../src/agent-session/acpmux/commandPlace";
import {
  hostLineText,
  isRawDaemonText,
  PEER_LINK_DEADLINE_MS,
  peerLinkFailure,
  peerLinkFailureShows,
  peerLinkLine,
} from "../src/agent-session/acpmux/hostLine";
import { NativeError } from "../src/agent-session/acpmux/nativeError";
import {
  answersInPlace,
  askItemId,
  heldPairs,
  needsYouItems,
  questionAnswers,
  tabItem,
  type NeedsYouInput,
} from "../src/agent-session/acpmux/needsYou/model";
import {
  failedRuns,
  failedSendText,
  heldSendNotice,
  isTrustCause,
  retryHelps,
  sendCause,
  sendRetriesItself,
} from "../src/agent-session/acpmux/sendFailure";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import type { AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import type { AgentQuestion } from "../src/agent-session/acpmux/question/model";

const mockT = ((key: string, vars?: Record<string, string | number>) =>
  vars ? `${key}:${JSON.stringify(vars)}` : key) as unknown as Parameters<typeof peerLinkLine>[1];

describe("Wave 50A — conversation/sha256.ts parity & edge cases", () => {
  test("sha256Hex matches node:crypto across block boundaries and large buffers", () => {
    const sizes = [0, 1, 3, 55, 56, 57, 63, 64, 65, 119, 120, 128, 1536, 4096, 16_384];
    for (const size of sizes) {
      const buf = new Uint8Array(size);
      for (let i = 0; i < size; i++) buf[i] = (i * 31 + 7) & 0xff;
      const expected = createHash("sha256").update(buf).digest("hex");
      expect(sha256Hex(buf)).toBe(expected);
    }
    expect(sha256Hex(new TextEncoder().encode("abc"))).toBe(
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    );
  });

  test("dataUrlSha256 handles valid padding, unpadded, whitespace, multi-chunk, and invalid base64", () => {
    expect(dataUrlSha256("data:image/png;base64,")).toBe(
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    );
    expect(dataUrlSha256("data:;base64,")).toBe("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");

    // 1-byte (==), 2-byte (=), 3-byte (no pad), and multi-chunk > 1536 bytes
    for (const len of [1, 2, 3, 4, 63, 64, 65, 1535, 1536, 1537, 5000]) {
      const bytes = new Uint8Array(len);
      for (let i = 0; i < len; i++) bytes[i] = (i * 53 + 11) & 0xff;
      const b64 = Buffer.from(bytes).toString("base64");
      const expected = createHash("sha256").update(bytes).digest("hex");
      expect(dataUrlSha256(`data:image/png;base64,${b64}`)).toBe(expected);
      // Unpadded form for len % 3 !== 0 matches WHATWG atob
      const unpadded = b64.replace(/=+$/, "");
      expect(dataUrlSha256(`data:image/png;base64,${unpadded}`)).toBe(expected);
    }

    // Embedded WHATWG ASCII whitespace (\t, \n, \f, \r, space)
    const abcHash = createHash("sha256").update("abc").digest("hex");
    expect(dataUrlSha256("data:text/plain;base64, \tY\nW\fJ\rj ")).toBe(abcHash);

    // Invalid headers and invalid base64 payloads
    expect(dataUrlSha256("https://example.com/a.png")).toBeUndefined();
    expect(dataUrlSha256("data:text/plain,hello")).toBeUndefined();
    expect(dataUrlSha256("data:base64,YWJj")).toBeUndefined();
    expect(dataUrlSha256("data:image/png;base64,YWJj!")).toBeUndefined();
    expect(dataUrlSha256("data:image/png;base64,YWJj\u00e9")).toBeUndefined();
    expect(dataUrlSha256("data:image/png;base64,YQ\v=")).toBeUndefined();
    expect(dataUrlSha256("data:image/png;base64,Y")).toBeUndefined();
    expect(dataUrlSha256("data:image/png;base64,a===")).toBeUndefined();
    expect(dataUrlSha256("data:image/png;base64,ab=")).toBeUndefined();
    expect(dataUrlSha256("data:image/png;base64,abc==")).toBeUndefined();
    expect(dataUrlSha256("data:image/png;base64,ab=c")).toBeUndefined();
    expect(dataUrlSha256("data:image/png;base64,abcd==")).toBeUndefined();
  });
});

describe("Wave 50A — tokenSplit.ts parity & edge cases", () => {
  test("callTokenSplit, resultTokenSplit, addSplit, and maxSplit preserve semantics and shapes", () => {
    expect(callTokenSplit({ inputTokens: 10 }, undefined)).toBeUndefined();
    expect(callTokenSplit({}, 10)).toBeUndefined();
    expect(
      callTokenSplit({ inputTokens: 100, cachedReadTokens: 200, cachedWriteTokens: 50, contextTokens: 500 }, 25),
    ).toEqual({ output: 25, input: 100, cacheRead: 200, cacheWrite: 50, context: 500 });
    expect(callTokenSplit({ inputTokens: -5, cachedReadTokens: Number.NaN, contextTokens: 0 }, 10)).toEqual({
      output: 10,
      input: 0,
      cacheRead: 0,
      cacheWrite: 0,
    });

    // Empty all-zero turn returns undefined
    expect(
      resultTokenSplit({ outputTokens: 0, inputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0 }),
    ).toBeUndefined();
    // Unmarked Claude harness keeps input fresh; unmarked Codex subtracts cache
    expect(
      resultTokenSplit(
        {
          outputTokens: 40,
          inputTokens: 1000,
          cacheReadTokens: 800,
          cacheWriteTokens: 50,
          contextTokens: 1200,
          modelCalls: 2,
        },
        { harness: "  CLAUDE-acp " },
      ),
    ).toEqual({ output: 40, input: 1000, cacheRead: 800, cacheWrite: 50, context: 1200, calls: 2 });
    expect(
      resultTokenSplit(
        { outputTokens: 40, inputTokens: 1000, cacheReadTokens: 800, cacheWriteTokens: 50 },
        { harness: "codex", family: "openai" },
      ),
    ).toEqual({ output: 40, input: 150, cacheRead: 800, cacheWrite: 50 });
    // Plain family "claude" on opencode subtracts cache; cmux + claude stays fresh; claude-* leaf stays fresh
    expect(
      resultTokenSplit(
        { outputTokens: 10, inputTokens: 500, cacheReadTokens: 400 },
        { harness: "opencode", family: "claude" },
      )?.input,
    ).toBe(100);
    expect(
      resultTokenSplit(
        { outputTokens: 10, inputTokens: 500, cacheReadTokens: 400 },
        { harness: "CMUX", family: "Claude" },
      )?.input,
    ).toBe(500);
    expect(
      resultTokenSplit({ outputTokens: 10, inputTokens: 500, cacheReadTokens: 400 }, { family: "claude-sr2" })?.input,
    ).toBe(500);
    // No chat named -> falls back to model name
    expect(
      resultTokenSplit({ outputTokens: 10, inputTokens: 500, cacheReadTokens: 400, model: "Sonnet-4" })?.input,
    ).toBe(500);
    expect(resultTokenSplit({ outputTokens: 10, inputTokens: 500, cacheReadTokens: 400, model: "gpt-5" })?.input).toBe(
      100,
    );

    const sum = addSplit(NO_TOKENS, { output: 10, input: 20, cacheRead: 30, cacheWrite: 5, context: 100 });
    expect(uncachedTokens(sum)).toBe(25);
    expect(cachedTokens(sum)).toBe(30);
    expect(addSplit(sum, { output: 5, input: 10, cacheRead: 0, cacheWrite: 0 })).toEqual({
      output: 15,
      input: 30,
      cacheRead: 30,
      cacheWrite: 5,
      context: 100,
    });
    expect(
      maxSplit(
        { output: 10, input: 50, cacheRead: 100, cacheWrite: 20, context: 200, calls: 2 },
        { output: 8, input: 70, cacheRead: 90, cacheWrite: 30, calls: 1 },
      ),
    ).toEqual({ output: 10, input: 70, cacheRead: 100, cacheWrite: 30, context: 200, calls: 2 });
  });

  test("antigravityTurnUsage, antigravityOutputTokens, and antigravityTokenSplit handle camel and snake keys", () => {
    expect(antigravityTurnUsage({ _meta: { antigravity: { turnUsage: { a: 1 }, usage: { a: 2 } } } })).toEqual({
      a: 1,
    });
    expect(antigravityTurnUsage({ _meta: { antigravity: { turnUsage: [], usage: { a: 2 } } } })).toEqual({ a: 2 });
    expect(antigravityTurnUsage({})).toBeUndefined();

    expect(antigravityOutputTokens({ output_tokens: 42 })).toBe(42);
    expect(antigravityOutputTokens({ total_tokens: 1000, promptTokens: 700 })).toBe(300);
    expect(antigravityOutputTokens({ promptTokens: 700 })).toBeUndefined();

    expect(
      antigravityTokenSplit(
        { used: 5000 },
        {
          input_tokens: 2000,
          cachedTokens: 1500,
          cache_creation_input_tokens: 100,
          total_tokens: 4000,
          reasoningTokens: 200,
          numCalls: 3,
        },
        200,
      ),
    ).toEqual({ output: 200, input: 2000, cacheRead: 1500, cacheWrite: 100, context: 5000, calls: 3 });

    // When total < input + output + thought + cached, subtract cached from input
    expect(antigravityTokenSplit({}, { inputTokens: 2000, cacheReadTokens: 1500, totalTokens: 2200 }, 200)).toEqual({
      output: 200,
      input: 500,
      cacheRead: 1500,
      cacheWrite: 0,
      context: 2000,
    });
  });
});

describe("Wave 50A — conversation/senderIdentity.ts parity & edge cases", () => {
  test("bareSender and senderName strip legacy suffix case-insensitively and keep bare names", () => {
    expect(bareSender("")).toEqual({ name: "", declared: false });
    expect(bareSender("chief")).toEqual({ name: "chief", declared: false });
    expect(bareSender("  worker-1  ")).toEqual({ name: "worker-1", declared: false });
    expect(bareSender("worker (v2)")).toEqual({ name: "worker (v2)", declared: false });
    expect(bareSender("agent-lane-2/lock-proof-routes (self-declared, unauthenticated)")).toEqual({
      name: "agent-lane-2/lock-proof-routes",
      declared: true,
    });
    expect(bareSender("  #36125  (Self-Declared, Unauthenticated) \u00a0")).toEqual({
      name: "#36125",
      declared: true,
    });
    expect(bareSender("(self-declared, unauthenticated)")).toEqual({ name: "", declared: true });
    expect(senderName("worker (self-declared, unauthenticated) ")).toBe("worker");
    expect(senderName("worker (v2)")).toBe("worker (v2)");
  });

  test("senderRecord, provenanceAuthenticated, relayAddress, hostTokenVerified, senderUnverified", () => {
    expect(senderRecord(null)).toBeUndefined();
    expect(senderRecord([])).toBeUndefined();
    expect(senderRecord({ label: "   ", harness: "" })).toBeUndefined();
    expect(senderRecord({ relay: {} })).toEqual({ relay: {} });
    expect(
      senderRecord({
        authenticated: true,
        label: "  chief  ",
        session: "s1",
        harness: "claude",
        relay: { by: "broker", machine: "test-host-1", session: "s2" },
      }),
    ).toEqual({
      verification: "verified",
      label: "chief",
      session: "s1",
      harness: "claude",
      relay: { by: "broker", machine: "test-host-1", session: "s2" },
    });
    expect(senderRecord({ authenticated: false })).toEqual({ verification: "declared" });
    expect(relayAddress({ machine: "test-host-1", session: "s2" })).toBe("test-host-1/s2");
    expect(relayAddress({ machine: "test-host-1" })).toBeUndefined();

    expect(provenanceAuthenticated(undefined)).toBe(false);
    expect(provenanceAuthenticated({ fromSessionId: "s-1" })).toBe(true);
    expect(provenanceAuthenticated({ fromSessionId: "   " })).toBe(false);
    expect(provenanceAuthenticated({ fromRelay: { by: "broker_1.a-b", machine: "test-host-1" } })).toBe(true);
    expect(provenanceAuthenticated({ fromRelay: { by: "a".repeat(65), machine: "test-host-1" } })).toBe(false);
    expect(provenanceAuthenticated({ fromRelay: { by: "bad name", machine: "test-host-1" } })).toBe(false);
    expect(provenanceAuthenticated({ fromRelay: [] })).toBe(false);

    expect(hostTokenVerified({ verified: true, verifiedBy: "host-token" })).toBe(true);
    expect(hostTokenVerified({ verified: true, verifiedBy: "other" })).toBe(false);
    expect(senderUnverified({ verification: "verified" }, true)).toBe(false);
    expect(senderUnverified({ verification: "declared" }, false)).toBe(true);
    expect(senderUnverified(undefined, true)).toBe(true);
    expect(senderUnverified(undefined, false)).toBe(false);
  });
});

describe("Wave 50A — cliOnlyCommands.ts parity & edge cases", () => {
  test("cliOnlyCommand parses Claude slash commands and rejects non-Claude/non-commands", () => {
    expect(cliOnlyCommand("/permissions", "codex")).toBeUndefined();
    expect(cliOnlyCommand("hello /permissions", "claude")).toBeUndefined();
    expect(cliOnlyCommand("/permissions", "claude")).toEqual({ name: "permissions", use: "access" });
    expect(cliOnlyCommand("  /DOCTOR --verbose ", "CLAUDE-sr")).toEqual({ name: "doctor", use: "terminal" });
    expect(cliOnlyCommand("/config", "claude_code")).toEqual({ name: "config", use: "terminal" });
    expect(cliOnlyCommand("/config   ", "claude")).toEqual({ name: "config", use: "terminal" });
    expect(cliOnlyCommand("/config theme=dark", "claude")).toBeUndefined();
    expect(cliOnlyCommand("/doctor.txt", "claude")).toBeUndefined();
    expect(cliOnlyCommand("/123", "claude")).toBeUndefined();
    expect(cliOnlyCommand("\u00a0/vim\u00a0", "claude")).toEqual({ name: "vim", use: "terminal" });
  });

  test("commandWaitsForTurn matches escaped and case-insensitive agent commands", () => {
    const cmds = [
      { name: "loop", source: "claude" },
      { name: "mcp__github__list", source: "claude" },
      { name: "model", source: "cmux" },
      { name: "mcp", source: "cmux", action: "mcp" },
    ];
    expect(commandWaitsForTurn("plain text", "claude", cmds)).toBe(false);
    expect(commandWaitsForTurn("/loop 5m check", "claude-sr", cmds)).toBe(true);
    expect(commandWaitsForTurn("/LOOP", "claude", cmds)).toBe(true);
    expect(commandWaitsForTurn("/mcp\\_\\_github\\_\\_list open", "claude", cmds)).toBe(true);
    expect(commandWaitsForTurn("/model opus", "claude", cmds)).toBe(false);
    expect(commandWaitsForTurn("/mcp", "claude", cmds)).toBe(false);
    expect(commandWaitsForTurn("/mcp list", "claude", cmds)).toBe(true);
    expect(commandWaitsForTurn("/loop", "codex", cmds)).toBe(false);
    expect(commandWaitsForTurn("/unknown", "claude", cmds)).toBe(false);
  });
});

describe("Wave 50A — commandPlace.ts parity & edge cases", () => {
  test("commandPlace handles --on forms, refusals, unicode spaces, and passthroughs", () => {
    expect(commandPlace(undefined)).toEqual({ rest: "" });
    expect(commandPlace("   ")).toEqual({ rest: "" });
    expect(commandPlace("fix tests")).toEqual({ rest: "fix tests" });
    expect(commandPlace("--online status")).toEqual({ rest: "--online status" });
    expect(commandPlace("--on")).toEqual({ refused: true, on: "" });
    expect(commandPlace("--on=")).toEqual({ refused: true, on: "" });
    expect(commandPlace("--on= foo")).toEqual({ refused: true, on: "" });
    expect(commandPlace("--on=CLOUD  fix the tests  ")).toEqual({ place: "cloud", rest: "fix the tests" });
    expect(commandPlace("  --on   HERE\t~/src ")).toEqual({ place: "here", rest: "~/src" });
    expect(commandPlace("--on\u00a0cloud\u00a0run")).toEqual({ place: "cloud", rest: "run" });
    expect(commandPlace("--on VM-1 run")).toEqual({ refused: true, on: "vm-1" });
  });

  test("handCloudStart / takeHandedCloudStart / receiveHandedCloudStart preserve TTL & merge semantics", () => {
    const data = new Map<string, string>();
    const store: HandoffStore = {
      getItem: (k) => data.get(k) ?? null,
      setItem: (k, v) => {
        data.set(k, v);
      },
      removeItem: (k) => {
        data.delete(k);
      },
    };
    const tok = handCloudStart(
      store,
      { prompt: "ship it", cwd: "/repo", agent: { harness: "claude", model: "opus" } },
      1000,
      "t1",
    );
    expect(tok).toBe("t1");
    const received = receiveHandedCloudStart<{
      cloudStartHandoff?: unknown;
      pickCloud?: unknown;
      draft?: string;
      newTab?: unknown;
    }>({ cloudStartHandoff: "t1", newTab: true }, false, store, 1000 + HANDED_CLOUD_START_TTL_MS);
    expect(received).toEqual({
      host: { cloudStartHandoff: "t1", pickCloud: true, draft: "ship it", newTab: { draft: "ship it", cwd: "/repo" } },
      folder: "/repo",
      agent: { harness: "claude", model: "opus" },
    });
    // One-time consumption
    expect(takeHandedCloudStart(store, "t1", 1000)).toBeUndefined();

    // Expired token dropped
    handCloudStart(store, { prompt: "late" }, 1000, "t2");
    expect(takeHandedCloudStart(store, "t2", 1000 + HANDED_CLOUD_START_TTL_MS + 1)).toBeUndefined();
    dropHandedCloudStart(store, "t2");

    // Reconnect ignores handoff
    handCloudStart(store, { prompt: "x" }, 1000, "t3");
    expect(receiveHandedCloudStart({ cloudStartHandoff: "t3" }, true, store, 1000)).toEqual({
      host: { cloudStartHandoff: "t3" },
    });
  });
});

describe("Wave 50A — hostLine.ts parity & edge cases", () => {
  test("peerLinkFailure, peerLinkFailureShows, isRawDaemonText, and hostLineText match exact rules", () => {
    expect(peerLinkFailure(new Error("Failed to fetch"))).toBeUndefined();
    expect(peerLinkFailure("peer_unreachable2: foo")).toBeUndefined();
    expect(peerLinkFailure("peer disconnected")).toEqual({});
    expect(peerLinkFailure("peer_unreachable: test-host-1 (reconnecting, last seen 10s)")).toEqual({
      peer: "test-host-1",
      peerState: "reconnecting",
    });
    expect(peerLinkFailure("peer_unreachable: test-host-1 (offline2)")).toEqual({});
    expect(peerLinkFailure({ reason: "peer_disconnected", data: { peer: "m1", peerState: "offline" } })).toEqual({
      peer: "m1",
      peerState: "offline",
    });

    expect(peerLinkFailureShows({ peerState: "connecting" }, PEER_LINK_DEADLINE_MS + 1)).toBe(false);
    expect(peerLinkFailureShows({ peerState: "degraded" }, PEER_LINK_DEADLINE_MS + 1)).toBe(false);
    expect(peerLinkFailureShows({ peerState: "restarting" }, PEER_LINK_DEADLINE_MS + 1)).toBe(false);
    expect(peerLinkFailureShows({ peerState: "offline" }, PEER_LINK_DEADLINE_MS, true)).toBe(false);
    expect(peerLinkFailureShows({ peerState: "offline" }, PEER_LINK_DEADLINE_MS - 1)).toBe(false);
    expect(peerLinkFailureShows({ peerState: "offline" }, PEER_LINK_DEADLINE_MS)).toBe(true);

    expect(isRawDaemonText("Quit cmux NIGHTLY, then try again.")).toBe(false);
    expect(isRawDaemonText("spawn.failed: exit code 1")).toBe(true);
    expect(isRawDaemonText("peer_unreachable: host")).toBe(true);
    expect(isRawDaemonText("run `acpmux host ls`")).toBe(true);
    expect(isRawDaemonText("try acpmux doctor")).toBe(true);
    expect(isRawDaemonText("WebSocket protocol error")).toBe(true);
    expect(isRawDaemonText("ECONNREFUSED")).toBe(true);

    const native = new NativeError({ code: "host_unavailable", userMessage: "Quit cmux NIGHTLY, then try again." });
    expect(hostLineText(native, "Quit cmux NIGHTLY, then try again.", mockT)).toEqual({
      line: "Quit cmux NIGHTLY, then try again.",
    });
    expect(
      hostLineText("peer_unreachable: test-host-1 (offline)", "peer_unreachable: test-host-1 (offline)", mockT),
    ).toEqual({
      line: 'host.peerUnreachable:{"machine":"test-host-1"}',
      detail: "peer_unreachable: test-host-1 (offline)",
    });
    expect(hostLineText(new Error("x"), "   ", mockT)).toEqual({ line: "host.unavailable" });
  });
});

describe("Wave 50A — needsYou/model.ts parity & edge cases", () => {
  test("needsYouItems, heldPairs, permissionAnswers, questionAnswers, and verify/chief classifiers", () => {
    const sessions = [
      { sessionId: "s-chief", name: "Chief", harness: "claude", indicator: "idle" },
      {
        sessionId: "s-not-chief",
        name: "Chieftain",
        harness: "claude",
        indicator: "waiting",
        updatedAt: 1_700_000_000_050,
        waitingOn: { on: "question", prompt: "Please verify the release" },
      },
      {
        sessionId: "s-child",
        name: "Worker",
        harness: "codex",
        spawnedBy: "s-chief",
        indicator: "waiting",
        updatedAt: 1_700_000_000_080,
        waitingOn: { on: "permission" },
      },
      { sessionId: "s-arch", name: "Old", archived: true, indicator: "idle" },
      {
        sessionId: "s-wait",
        name: "NoMatch",
        indicator: "waiting",
        updatedAt: 1_700_000_000_040,
        waitingOn: { on: "question", prompt: "can  you check double space" },
      },
    ] as unknown as AcpmuxSessionEntry[];

    const qSingle: AgentQuestion = {
      source: { harness: "claude" },
      items: [
        {
          id: "q1",
          prompt: "Could you review this?",
          multiSelect: false,
          options: [
            { id: "a", label: "Yes" },
            { id: "b", label: "No" },
          ],
        },
      ],
    } as unknown as AgentQuestion;

    expect(answersInPlace(qSingle)).toBe(true);
    expect(questionAnswers(qSingle)).toEqual([
      { id: "a", label: "Yes", tone: "choice" },
      { id: "b", label: "No", tone: "choice" },
    ]);
    expect(questionAnswers({ ...qSingle, source: { harness: "acp" } } as unknown as AgentQuestion)).toEqual([]);

    const rows = [
      { id: "r1", kind: "user", text: "hi" },
      {
        id: "r2",
        kind: "agentPair",
        agentPair: { peer: "p1", peerName: "Peer 1", resumed: false, held: [{ text: "msg 1" }] },
      },
      {
        id: "r3",
        kind: "agentPair",
        agentPair: { peer: "p2", peerName: "Peer 2", resumed: true, held: [{ text: "msg 2" }] },
      },
    ] as unknown as AcpmuxRow[];

    expect(heldPairs([])).toEqual([]);
    expect(heldPairs(rows)).toHaveLength(1);
    expect(heldPairs(rows)[0]!.peer).toBe("p1");

    const input: NeedsYouInput = {
      sessions,
      asks: [
        {
          sessionId: "s-chief",
          at: 1_700_000_000_200,
          permission: {
            permissionId: "perm-1",
            title: "Run tests",
            command: "bun test",
            turnId: "t1",
            options: [
              { id: "alw", name: "Always", kind: "allow_always", allow: true },
              { id: "ok", name: "Allow", kind: "allow_once", allow: true },
              { id: "no", name: "Deny", kind: "reject_once", allow: false },
            ],
          } as any,
        },
        {
          sessionId: "s-arch",
          at: 1_700_000_000_300,
          permission: { permissionId: "perm-arch", title: "Ignored", options: [] } as any,
        },
      ],
      open: { sessionId: "s-child", rows },
      tabs: [{ tabId: "tab-1", workspaceTitle: "WS", tabTitle: "Auth", reason: "Log in", atMs: 1_700_000_000_120 }],
    };

    const items = needsYouItems(input);
    expect(items.map((x) => x.id)).toEqual([
      askItemId("perm-1"),
      "tab:tab-1",
      "chat:s-not-chief",
      "chat:s-wait",
      "held:s-child:p1",
    ]);
    expect(items[0]!.who.chief).toBe(true);
    expect(items[0]!.answers).toEqual([
      { id: "ok", label: "Allow", tone: "allow" },
      { id: "no", label: "Deny", tone: "deny" },
    ]);
    expect(items[2]!.kind).toBe("verify");
    expect(items[2]!.who.chief).toBe(false);
    // Double space in "can  you check" must NOT match `can you\s+`
    expect(items[3]!.kind).toBe("decision");
    expect(items[4]!.who.via).toBe("Chief");
    expect(tabItem({ tabId: "t", workspaceTitle: "W", tabTitle: "", reason: "Check", atMs: 0 })).toEqual({
      id: "tab:t",
      kind: "tab",
      sessionId: "",
      ask: "Check",
      who: { name: "W", chief: false },
      answers: [],
      tabId: "t",
    });
  });
});

describe("Wave 50A — sendFailure.ts parity & edge cases", () => {
  test("sendCause, isTrustCause, retryHelps, sendRetriesItself, failedSendText, heldSendNotice", () => {
    expect(sendCause({ reason: "trust.pending" })).toBe("trust-pending");
    expect(sendCause({ reason: "trust.untrusted" })).toBe("trust-untrusted");
    expect(sendCause({ reason: "message.too_large" })).toBe("too-large");
    expect(sendCause({ code: "transport.intent_invalid" })).toBe("pane");
    expect(sendCause({ code: "native.not_connected" })).toBe("host-away");
    expect(sendCause({ code: "native.timed_out" })).toBe("host-away");
    expect(sendCause({})).toBe("other");

    expect(isTrustCause("trust-pending")).toBe(true);
    expect(isTrustCause("other")).toBe(false);
    expect(retryHelps("too-large")).toBe(false);
    expect(retryHelps("host-away")).toBe(true);

    expect(sendRetriesItself(null)).toBe(false);
    expect(sendRetriesItself({ reason: "trust.pending" })).toBe(false);
    expect(sendRetriesItself({ reason: "message.too_large" })).toBe(false);
    expect(sendRetriesItself({ code: "transport.intent_invalid" })).toBe(false);
    expect(sendRetriesItself({ code: "native.not_connected" })).toBe(true);
    expect(sendRetriesItself({ code: "native.other" })).toBe(true);
    expect(sendRetriesItself({ reason: "deadline_exceeded" })).toBe(true);
    expect(sendRetriesItself({ code: "timeout" })).toBe(true);
    expect(sendRetriesItself({ code: "transport.closed" })).toBe(true);
    expect(sendRetriesItself({ reason: "peer_unreachable" })).toBe(true);
    expect(sendRetriesItself({ error: "peer_disconnected: host" })).toBe(true);
    expect(sendRetriesItself({ reason: "rate_limit_exceeded" })).toBe(true);
    expect(sendRetriesItself({ code: "provider_OVERLOADED" })).toBe(true);
    expect(sendRetriesItself({ error: "WebSocket is not open: readyState 3 (CLOSED)" })).toBe(true);
    expect(sendRetriesItself({ code: "bad", reason: "rejected", error: "nope" })).toBe(false);

    expect(heldSendNotice({ code: "native.timed_out" })).toBeUndefined();
    const tooLarge = failedSendText({ reason: "message.too_large" }, false, [
      { id: "a1", name: "small.txt", text: "123" } as any,
      { id: "a2", name: "huge.png", data: "x".repeat(500) } as any,
    ]);
    expect(tooLarge).toContain("huge.png");
    const stripped = failedSendText(
      Object.assign(new Error("bad_input: missing field"), { reason: "bad_input" }),
      false,
    );
    expect(stripped).toContain("missing field");
    expect(stripped).not.toContain("bad_input:");
  });

  test("failedRuns preserves previous Map identity on unchanged empty and non-empty transcripts", () => {
    const cleanRows = [
      { id: "u1", kind: "user", text: "hi" },
      { id: "a1", kind: "assistant", text: "hello" },
    ] as unknown as AcpmuxRow[];
    const empty1 = failedRuns(cleanRows);
    expect(empty1.size).toBe(0);
    const empty2 = failedRuns(cleanRows, empty1);
    expect(empty2).toBe(empty1);

    const rowsWithFailures = [
      { id: "u1", kind: "user", failed: true, delivery: { reason: "r1", code: "c1" } },
      { id: "d1", kind: "date" },
      { id: "u2", kind: "user", failed: true, delivery: { reason: "r1", code: "c1" } },
      { id: "u3", kind: "user", failed: true, delivery: { reason: "r2", code: "c1" } },
    ] as unknown as AcpmuxRow[];
    const runs1 = failedRuns(rowsWithFailures);
    expect(runs1.get("u1")!.rowIds).toEqual(["u1", "u2"]);
    expect(runs1.get("u2")).toBe(runs1.get("u1"));
    expect(runs1.get("u3")!.rowIds).toEqual(["u3"]);
    expect(failedRuns(rowsWithFailures, runs1)).toBe(runs1);
  });
});
