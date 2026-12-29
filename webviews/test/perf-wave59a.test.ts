import { describe, expect, test } from "bun:test";
import { forwardAttachRefused, plainAttach, settledAttachFailed } from "../src/agent-session/acpmux/attachParams";
import {
  autoSignIn,
  harnessLoginAgent,
  localAgentLogin,
  localApiKeyLogin,
  loginAgent,
  offersGateway,
  refusedStartSignIn,
  signInURL,
  signsInRemotely,
} from "../src/agent-session/acpmux/cloudAgentLogin";
import { autoEditEnvironment, autoEnvironment } from "../src/agent-session/acpmux/cloudEnvironmentChoice";
import { bgDoneNotice } from "../src/agent-session/acpmux/conversation/bgDoneNotice";
import { localCommand, localCommandNames } from "../src/agent-session/acpmux/localCommands";
import { folderChats, withFolderCommands } from "../src/agent-session/acpmux/newtab/folderCommands";
import { pendingSpeed } from "../src/agent-session/acpmux/pendingSpeed";
import { connectorsSection } from "../src/agent-session/acpmux/session-info/native/connectors";
import type { CloudEnvironment } from "../src/pages/cloud/environmentModel";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import type { SlashCommand } from "../src/agent-session/acpmux/slashCommands";
import type { Translate } from "../src/agent-session/acpmux/i18n";

const mockT: Translate = ((key: string, params?: Record<string, unknown>) =>
  params ? `${key}:${JSON.stringify(params)}` : key) as Translate;

describe("Wave 59A pure-TS hot-path optimizations", () => {
  test("cloudAgentLogin: loginAgent, harnessLoginAgent, offersGateway", () => {
    expect(loginAgent("claude")).toBe("claude");
    expect(loginAgent("codex")).toBe("codex");
    expect(loginAgent("gemini")).toBe("gemini");
    expect(loginAgent("antigravity")).toBe("antigravity");
    expect(loginAgent("grok")).toBe("grok");
    expect(loginAgent("cursor")).toBe("cursor");
    expect(loginAgent("opencode")).toBe("opencode");
    expect(loginAgent("Claude")).toBeUndefined();
    expect(loginAgent(undefined)).toBeUndefined();

    expect(harnessLoginAgent("claude")).toBe("claude");
    expect(harnessLoginAgent("claude-cr")).toBe("claude");
    expect(harnessLoginAgent("codex_cli")).toBe("codex");
    expect(harnessLoginAgent("unknown")).toBeUndefined();

    expect(offersGateway("Use cmux's gateway")).toBe(true);
    expect(offersGateway("Please Use cmux’s gateway to proceed.")).toBe(true);
    expect(offersGateway("xUse cmux's gateway and Use cmux’s gateway!")).toBe(true);
    expect(offersGateway("xUse cmux's gateway")).toBe(false);
    expect(offersGateway("Use cmux's gateway2")).toBe(false);
    expect(offersGateway("Use cmux`s gateway")).toBe(false);
    expect(offersGateway(undefined)).toBe(false);
  });

  test("cloudAgentLogin: signInURL and autoSignIn edge cases", () => {
    expect(signInURL("https://claude.ai/login")).toBe("https://claude.ai/login");
    expect(signInURL("https://CLAUDE.AI/login")).toBe("https://claude.ai/login");
    expect(signInURL("http://claude.ai/login")).toBeUndefined();
    expect(signInURL("https://user:pass@claude.ai/login")).toBeUndefined();
    expect(signInURL("https://claude.ai:8443/login")).toBeUndefined();
    expect(signInURL("https://evil.example.com/login")).toBeUndefined();
    expect(signInURL("https:auth.x.ai")).toBe("https://auth.x.ai/");
    expect(signInURL(42)).toBeUndefined();

    const claudeAuto = autoSignIn(
      "https://claude.ai/oauth/authorize?client_id=abc&redirect_uri=http%3A%2F%2Flocalhost%3A43210%2Fcallback&state=1",
    );
    expect(claudeAuto?.port).toBe(43210);
    expect(
      autoSignIn("https://accounts.google.com/o/oauth2/auth?redirect_uri=http://localhost:8080/oauth2callback")?.port,
    ).toBe(8080);
    expect(
      autoSignIn("https://auth.openai.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback")
        ?.port,
    ).toBe(1455);
    expect(autoSignIn("https://claude.ai/oauth?redirect%5Furi=http%3A%2F%2Flocalhost%3A9000%2Fcallback")?.port).toBe(
      9000,
    );
    expect(
      autoSignIn(
        "https://claude.ai/oauth?redirect_uri=http://localhost:8080/callback&redirect_uri=http://localhost:8081/callback",
      ),
    ).toBeUndefined();
    expect(autoSignIn("https://claude.ai/oauth?redirect_uri=http://localhost:080/callback")).toBeUndefined();
    expect(autoSignIn("https://claude.ai/oauth?redirect_uri=http://localhost:65536/callback")).toBeUndefined();
    expect(autoSignIn("https://auth.openai.com/authorize?redirect_uri=http://127.0.0.1:1455/callback")).toBeUndefined();
  });

  test("cloudAgentLogin: signsInRemotely, leaf harness checks, refusedStartSignIn", () => {
    expect(signsInRemotely("claude /login")).toBe(true);
    expect(signsInRemotely("CLAUDE_CONFIG_DIR=/tmp/c /usr/local/bin/claude auth login")).toBe(true);
    expect(signsInRemotely("CODEX_HOME=/tmp/x codex login --device-auth")).toBe(true);
    expect(signsInRemotely("CODEX_HOME=/tmp/x codex login")).toBe(false);
    expect(signsInRemotely("FOO=1 BAR=2")).toBe(false);
    expect(signsInRemotely("FOO=--device-auth")).toBe(false);
    expect(signsInRemotely("FOO=1 --device-auth")).toBe(true);
    expect(signsInRemotely("  \t\u00a0ENV_1=a\tclaude\t/login  ")).toBe(true);
    expect(signsInRemotely("1BAD=x claude /login")).toBe(false);
    expect(signsInRemotely("")).toBe(false);

    const baseOpts = {
      connected: true,
      machineID: undefined,
      sessionId: "s1",
      harness: "local/claude",
      supported: true,
      gesture: async () => undefined,
      openURL: () => undefined,
      isCurrent: () => true,
      currentClient: () => undefined,
    };
    expect(localApiKeyLogin(baseOpts)?.agent).toBe("claude");
    expect(localAgentLogin({ ...baseOpts, harness: "local/codex" })?.agent).toBe("codex");
    expect(localAgentLogin({ ...baseOpts, harness: "local/claude-cr" })).toBeUndefined();

    const localCard = localAgentLogin(baseOpts);
    expect(
      refusedStartSignIn({
        startsElsewhere: false,
        elsewhereCard: undefined,
        localCard,
        loginCommand: "claude /login",
      }),
    ).toEqual({ agentSignIn: localCard, runsLogin: true });
    expect(
      refusedStartSignIn({
        startsElsewhere: true,
        elsewhereCard: undefined,
        localCard,
        loginCommand: "claude /login",
      }),
    ).toEqual({ runsLogin: false });
  });

  test("localCommands: fast-path matching, case-insensitivity, whitespace, and cached names", () => {
    expect(localCommand("/mcp", "claude")).toEqual({
      name: "mcp",
      action: { kind: "section", section: "connectors" },
    });
    expect(localCommand("  /COST  ", "claude-code")).toEqual({
      name: "cost",
      action: { kind: "section", section: "usage" },
    });
    expect(localCommand("\u00a0/Usage\n", "claude")).toEqual({
      name: "usage",
      action: { kind: "section", section: "usage" },
    });
    expect(localCommand("/HELP", "CLAUDE")).toEqual({
      name: "help",
      action: { kind: "commands" },
    });
    expect(localCommand("/diff", "codex")).toEqual({
      name: "diff",
      action: { kind: "changes" },
    });
    expect(localCommand("/SKILLS", "codex-cli")).toEqual({
      name: "skills",
      action: { kind: "commands" },
    });
    expect(localCommand("/diff", "claude")).toBeUndefined();
    expect(localCommand("/cost", "codex")).toBeUndefined();
    expect(localCommand("/mcp arg", "claude")).toBeUndefined();
    expect(localCommand("normal prompt", "claude")).toBeUndefined();
    expect(localCommand("", "claude")).toBeUndefined();
    expect(localCommand("/mcp", "gemini")).toBeUndefined();
    expect(localCommand("/mcp", undefined)).toBeUndefined();

    expect(localCommandNames("claude")).toEqual(["mcp", "cost", "usage", "help"]);
    expect(localCommandNames("codex-cli")).toEqual(["mcp", "diff", "usage", "skills"]);
    expect(localCommandNames("gemini")).toEqual([]);
    expect(localCommandNames(undefined)).toEqual([]);
  });

  test("attachParams: plainAttach mutation safety and refusal classifiers", () => {
    const local = plainAttach("s1", {
      settled: true,
      visible: true,
      local: true,
      maxBytes: 262144,
    });
    expect(local.settled).toBe(true);
    expect("afterSeq" in local).toBe(false);
    const localKinds = Array.isArray(local.kinds) ? local.kinds : [];
    expect(localKinds.length).toBe(15);
    const prevKindsLen = localKinds.length;
    localKinds.push("custom");
    const localAgain = plainAttach("s1", {
      settled: true,
      visible: true,
      local: true,
      maxBytes: 262144,
    });
    expect(Array.isArray(localAgain.kinds) ? localAgain.kinds.length : 0).toBe(prevKindsLen);

    const forward = plainAttach("s1", {
      settled: true,
      visible: false,
      attending: false,
      local: false,
      maxBytes: 131072,
      limit: 200,
      afterSeq: 42,
    });
    expect("settled" in forward).toBe(false);
    expect(forward.afterSeq).toBe(42);
    expect(Array.isArray(forward.kinds) ? forward.kinds.length : 0).toBe(8);
    expect(forward.attending).toBe(false);

    expect(settledAttachFailed({ code: "transport.intent_invalid" })).toBe(true);
    expect(settledAttachFailed({ message: "unknown param: SETTLED" })).toBe(true);
    expect(settledAttachFailed({ reason: "ssettled" })).toBe(true);
    expect(settledAttachFailed({ message: "settle" })).toBe(false);
    expect(settledAttachFailed(undefined)).toBe(false);

    expect(forwardAttachRefused({ code: "transport.intent_invalid" })).toBe(true);
    expect(forwardAttachRefused({ message: "unsupported afterSeq" })).toBe(true);
    expect(forwardAttachRefused({ message: "unsupported afterseq" })).toBe(false);
    expect(forwardAttachRefused({ code: "closed" })).toBe(false);
  });

  test("bgDoneNotice: zero-regex exit parsing, unverified masking, and outcomes", () => {
    const ok = bgDoneNotice({
      promptId: "bg-done-1",
      _meta: {
        provenance: {
          kind: "notice",
          bgTaskId: "t1",
          bgTaskDescription: "build",
          notice: { title: "Background task finished (exit 0)" },
        },
      },
    });
    expect(ok).toEqual({
      promptId: "bg-done-1",
      description: "build",
      failed: false,
      exit: 0,
    });

    const unverified = bgDoneNotice({
      promptId: "bg-done-2",
      _meta: {
        provenance: {
          kind: "notice",
          bgTaskId: "t2",
          notice: { title: "Finished (exit 0; this command's exit may not be its own)" },
        },
      },
    });
    expect(unverified).toEqual({
      promptId: "bg-done-2",
      description: "t2",
      failed: false,
      unverified: true,
      exit: 0,
    });

    const negative = bgDoneNotice({
      promptId: "bg-done-3",
      _meta: {
        provenance: {
          kind: "notice",
          bgTaskId: "t3",
          notice: { title: "(exit bogus) then terminated (exit -15)" },
        },
      },
    });
    expect(negative).toEqual({
      promptId: "bg-done-3",
      description: "t3",
      failed: true,
      exit: -15,
    });

    const secondUnverified = bgDoneNotice({
      promptId: "bg-done-4",
      _meta: {
        provenance: {
          kind: "notice",
          bgTaskId: "t4",
          notice: { title: "(exit 0) and (exit 0;)" },
        },
      },
    });
    expect(secondUnverified?.unverified).toBe(true);
    expect(secondUnverified?.failed).toBe(false);

    expect(bgDoneNotice({ promptId: "normal-1" })).toBeUndefined();
    expect(bgDoneNotice(undefined)).toBeUndefined();
  });

  test("folderCommands: scalar top-3 tie-breaking and withFolderCommands merging", () => {
    const sessions = [
      { sessionId: "a", harness: "claude", cwd: "/p", updatedAt: 100 },
      { sessionId: "b", harness: "claude", cwd: "/p", updatedAt: 100 },
      { sessionId: "c", harness: "claude", cwd: "/p", updatedAt: 100 },
      { sessionId: "d", harness: "claude", cwd: "/p", updatedAt: 100 },
      { sessionId: "e", harness: "claude", cwd: "/p", updatedAt: 200 },
      { sessionId: "f", harness: "claude", cwd: "/p", updatedAt: 150 },
      { sessionId: "peer", harness: "claude", cwd: "/p", updatedAt: 999, peer: "remote" },
      { sessionId: "other", harness: "codex", cwd: "/p", updatedAt: 999 },
    ];
    expect(folderChats(sessions, "claude", "/p")).toEqual(["e", "f", "a"]);
    expect(folderChats(sessions.slice(0, 1), "claude", "/p")).toEqual(["a"]);
    expect(folderChats(sessions.slice(0, 2), "claude", "/p")).toEqual(["a", "b"]);
    expect(folderChats([], "claude", "/p")).toEqual([]);
    expect(folderChats(sessions, undefined, "/p")).toEqual([]);

    const listed: SlashCommand[] = [
      { name: "status", source: "cmux", description: "" },
      { name: "ext", source: "extension", description: "" },
    ];
    const kept: SlashCommand[] = [
      { name: "status", source: "cmux", description: "" },
      { name: "review", source: "agent", description: "" },
      { name: "deploy", source: "skill", description: "" },
      { name: "daily", source: "prompt", description: "" },
    ];
    const merged = withFolderCommands(listed, kept);
    expect(merged.map((c) => c.name)).toEqual(["status", "ext", "review", "deploy", "daily"]);
    const alreadyHasOwn = [...listed, kept[1]!];
    expect(withFolderCommands(alreadyHasOwn, kept)).toBe(alreadyHasOwn);
    expect(withFolderCommands(listed, undefined)).toBe(listed);
  });

  test("pendingSpeed: single-pass catalog lookup and tier formatting", () => {
    const snap = {
      switching: false,
      summary: { harness: "codex", model: "gpt-5.4" },
      catalog: [
        { id: "claude", models: [{ id: "sonnet", fast: true }] },
        {
          id: "codex",
          models: [
            {
              id: "gpt-5.4",
              serviceTiers: ["default", { id: "fast", name: "Fast", description: "Lower latency" }, "priority"],
            },
            { id: "default-only", serviceTiers: ["default"] },
          ],
        },
      ],
    } as unknown as AcpmuxSnapshot;

    expect(pendingSpeed(snap)).toEqual({
      id: "fast-mode",
      currentValue: "default",
      options: [
        { value: "default" },
        { value: "fast", name: "Fast", description: "Lower latency" },
        { value: "priority", name: "priority" },
      ],
    });
    expect(
      pendingSpeed({ ...snap, summary: { harness: "claude", model: "sonnet" } } as unknown as AcpmuxSnapshot),
    ).toEqual({
      id: "fast-mode",
      currentValue: "off",
      options: [{ value: "off" }, { value: "on" }],
    });
    expect(
      pendingSpeed({ ...snap, summary: { harness: "codex", model: "default-only" } } as unknown as AcpmuxSnapshot),
    ).toBeUndefined();
    expect(
      pendingSpeed({
        ...snap,
        summary: { harness: "codex", model: "gpt-5.4", sessionId: "s1" },
      } as unknown as AcpmuxSnapshot),
    ).toBeUndefined();
  });

  test("cloudEnvironmentChoice: single-pass team > personal > any default priority", () => {
    const env = (id: string, name: string, is_default: boolean, scope?: "team" | "personal"): CloudEnvironment =>
      ({ id, name, is_default, scope }) as CloudEnvironment;

    expect(autoEnvironment([env("p1", "Personal", true, "personal"), env("t1", "Team", true, "team")])).toEqual({
      id: "t1",
      name: "Team",
    });
    expect(autoEnvironment([env("u1", "Unscoped", true), env("p1", "Personal", true, "personal")])).toEqual({
      id: "p1",
      name: "Personal",
    });
    expect(autoEnvironment([env("u1", "Unscoped", true)])).toEqual({
      id: "u1",
      name: "Unscoped",
    });
    expect(autoEnvironment([env("n1", "None", false, "team")])).toBeUndefined();

    expect(autoEditEnvironment([env("p1", "Personal", true, "personal"), env("t1", "Team", true, "team")])).toBe("t1");
    expect(autoEditEnvironment([env("p1", "Personal", true, "personal")])).toBeUndefined();
  });

  test("connectorsSection: builds rows and action order with and without iMessage", () => {
    const actionsLog: string[] = [];
    const actions = {
      add: (id: string, _fn: () => unknown) => {
        actionsLog.push(id);
        return id;
      },
    };
    const section = connectorsSection(
      {
        servers: [
          { name: "github", status: "connected" },
          { name: "linear", status: "pending" },
          { name: "slack", status: "failed" },
        ],
        onReconnect: async () => undefined,
        reconnecting: { slack: "reconnecting" },
        open: true,
        pendingShown: true,
        imessage: {
          data: {
            status: "connected",
            error: null,
            sends_enabled: false,
            threads: [
              { chat_id: 1, title: "Team", participants: ["A"], is_group: true },
              { chat_id: 2, title: "", participants: ["Alice", "Bob"], is_group: false },
            ],
          },
          busy: false,
          expanded: true,
          stillTrying: false,
          perform: async () => undefined,
          toggle: () => undefined,
        },
      },
      actions as never,
      mockT,
    );
    expect(section).toBeDefined();
    expect(section!.rows.map((r) => r.id)).toEqual([
      "imessage",
      "imessage:consent",
      "imessage:threads",
      "imessage:thread:1",
      "imessage:thread:2",
      "imessage:disconnect",
      "github",
      "linear",
      "slack",
    ]);
    expect(actionsLog).toEqual([
      "connectors.reconnect:slack",
      "imessage:toggle",
      "imessage:automation",
      "imessage:disconnect",
    ]);
  });
});
