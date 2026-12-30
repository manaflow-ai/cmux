import { describe, expect, test } from "bun:test";
import { extraConfigOptions, optionValueName } from "../src/agent-session/acpmux/agentOptions";
import { extensionChipsFrom, withChipText } from "../src/agent-session/acpmux/composer/extensionChipModel";
import {
  agentNames,
  agentViews,
  looksLikeId,
  recipientName,
  shortId,
} from "../src/agent-session/acpmux/conversation/agentNames";
import { startedTasks, startsTask } from "../src/agent-session/acpmux/conversation/taskLines";
import type { Translate } from "../src/agent-session/acpmux/i18n";
import { imageLabel, isPlaceholderImageName, numberedImageLabels } from "../src/agent-session/acpmux/imageLabel";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { environmentSection, type EnvironmentInput } from "../src/agent-session/acpmux/session-info/native/environment";
import type { NativeInfoActions } from "../src/agent-session/acpmux/session-info/native/model";
import { pullRequestDiffUrl } from "../src/agent-session/acpmux/session-info/pullRequestDiff";
import type { Subagent } from "../src/agent-session/acpmux/subagents/subagentFold";
import { ProtocolError, ProtocolErrorCode } from "../src/protocol/errors";
import { Session } from "../src/protocol/session";
import type { Transport, TransportCloseInfo, TransportMessage } from "../src/protocol/transport";

const stubTranslate: Translate = ((key: string, vars?: Record<string, string | number>) => {
  if (!vars) return key;
  const parts = Object.entries(vars)
    .map(([k, v]) => `${k}=${v}`)
    .join(",");
  return `${key}(${parts})`;
}) as Translate;

function createMockTransport() {
  let onMsg: ((msg: TransportMessage) => void) | undefined;
  let onCloseCb: ((info: TransportCloseInfo) => void) | undefined;
  let isClosed = false;
  const sent: TransportMessage[] = [];
  const batches: TransportMessage[][] = [];
  const transport: Transport & {
    deliver(msg: TransportMessage): void;
    sent: TransportMessage[];
    batches: TransportMessage[][];
  } = {
    get closed() {
      return isClosed;
    },
    sent,
    batches,
    send(msg: TransportMessage) {
      sent.push(msg);
    },
    sendBatch(msgs: readonly TransportMessage[]) {
      batches.push([...msgs]);
      for (const m of msgs) sent.push(m);
    },
    close() {
      isClosed = true;
      onCloseCb?.({ reason: "closed" });
    },
    onMessage(cb) {
      onMsg = cb;
      return () => {
        onMsg = undefined;
      };
    },
    onClose(cb) {
      onCloseCb = cb;
      return () => {
        onCloseCb = undefined;
      };
    },
    deliver(msg: TransportMessage) {
      onMsg?.(msg);
    },
  };
  return transport;
}

describe("Wave 63C: protocol/session.ts", () => {
  test("single-message flush skips sendBatch while multi-message tick uses sendBatch", async () => {
    const transport = createMockTransport();
    const session = new Session(transport, { role: "client" });

    const p1 = session.call("ping", undefined);
    await Promise.resolve();
    expect(transport.batches.length).toBe(0);
    expect(transport.sent.length).toBe(1);
    const req1 = JSON.parse(transport.sent[0] as string) as { t: string; id: number; op: string; params: unknown };
    expect(req1).toEqual({ t: "call", id: 1, op: "ping", params: {} });
    transport.deliver(JSON.stringify({ t: "ok", id: 1, value: "pong" }));
    expect(await p1).toBe("pong");

    const p2 = session.call("a", { n: 1 }, { opid: "op_1:client.req-2" });
    const p3 = session.call("b", { n: 2 });
    await Promise.resolve();
    expect(transport.batches.length).toBe(1);
    expect(transport.batches[0]!.length).toBe(2);
    transport.deliver(JSON.stringify({ t: "ok", id: 2, value: 10 }));
    transport.deliver(JSON.stringify({ t: "err", id: 3, code: "cmux.test.err", message: "boom", retryable: false }));
    expect(await p2).toBe(10);
    await expect(p3).rejects.toMatchObject({ code: "cmux.test.err", message: "boom" });
    session.close();
  });

  test("opid validation parity across valid and invalid boundaries", async () => {
    const transport = createMockTransport();
    const session = new Session(transport, { role: "client" });
    const maxValid = "a".repeat(128);
    const tooLong = "a".repeat(129);

    for (const bad of ["", tooLong, "has space", "bad/slash", "bad?q"]) {
      await expect(session.call("op", {}, { opid: bad })).rejects.toBeInstanceOf(ProtocolError);
    }

    const okCall = session.call("op", {}, { opid: maxValid });
    await Promise.resolve();
    const last = JSON.parse(transport.sent[transport.sent.length - 1] as string) as { id: number; opid: string };
    expect(last.opid).toBe(maxValid);
    transport.deliver(JSON.stringify({ t: "ok", id: last.id, value: true }));
    expect(await okCall).toBe(true);
    session.close();
  });

  test("events without opid reuse shared empty meta and honor abort signals", async () => {
    const transport = createMockTransport();
    const session = new Session(transport, { role: "client" });
    const metas: Array<{ opid?: string }> = [];
    const controller = new AbortController();

    const subPromise = session.subscribe("events.stream", {
      signal: controller.signal,
      onEvent(_data, _seq, meta) {
        metas.push(meta);
      },
    });
    await Promise.resolve();
    const subReq = JSON.parse(transport.sent[0] as string) as { id: number };
    transport.deliver(JSON.stringify({ t: "ok", id: subReq.id, value: { sub: 7 } }));
    const sub = await subPromise;

    transport.deliver(JSON.stringify({ t: "ev", sub: 7, seq: 1, data: { x: 1 } }));
    transport.deliver(JSON.stringify({ t: "ev", sub: 7, seq: 2, data: { x: 2 }, opid: "op-9" }));
    transport.deliver(JSON.stringify({ t: "ev", sub: 7, seq: 3, data: { x: 3 } }));

    expect(metas.length).toBe(3);
    expect(metas[0]).toEqual({});
    expect(metas[0]).toBe(metas[2]);
    expect(metas[1]).toEqual({ opid: "op-9" });

    controller.abort();
    expect(sub.lastSeq).toBeNull();

    const callAbort = new AbortController();
    const pending = session.call("slow", {}, { signal: callAbort.signal });
    callAbort.abort();
    await expect(pending).rejects.toMatchObject({ code: ProtocolErrorCode.cancelled });
    session.close();
  });
});

describe("Wave 63C: agentOptions.ts", () => {
  type Summary = NonNullable<AcpmuxSnapshot["summary"]>;
  type Opt = NonNullable<Summary["configOptions"]>[number];

  const makeOpt = (id: string, name: string | undefined, category?: string, values = ["a", "b"]): Opt => ({
    id,
    name: name ?? id,
    category,
    currentValue: values[0],
    options: values.map((v) => ({ value: v, name: v.toUpperCase() })),
  });

  function refExtraConfigOptions(summary: AcpmuxSnapshot["summary"]): Opt[] {
    const codex = (v: string | undefined) => {
      const id = (v ?? "").toLowerCase();
      return id === "codex" || id.startsWith("codex-") || id.startsWith("codex_");
    };
    const isCodex = codex(summary?.family) || codex(summary?.harness);
    const hasModes = (summary?.modes?.availableModes.length ?? 0) > 0;
    const effortIds = new Set([
      "effort",
      "reasoning_effort",
      "reasoning",
      "thinking",
      "thinking_level",
      "thought_level",
    ]);
    return (summary?.configOptions ?? []).filter((option) => {
      if (option.options.length < 2) return false;
      if (summary?.harness === "cloud-v2" && option.id.startsWith("cloud_")) return false;
      if (summary?.harness === "cloud-v2" && option.id === "agent") return false;
      if (isCodex && (option.id === "collaboration_mode" || option.category === "collaboration_mode")) return false;
      if (option.id === "model" || option.category === "model") return false;
      if (option.category === "thought_level" || effortIds.has(option.id)) return false;
      if (option.id === "ultracode" || option.id === "fast-mode" || /fast[ _-]?mode/i.test(option.name ?? ""))
        return false;
      if (hasModes && (option.id === "mode" || option.category === "mode")) return false;
      if (option.id === "session-recap" || /^session[ _-]?recap$/i.test(option.name ?? "")) return false;
      if (option.id === "prompt-suggestions" || /^prompt[ _-]?suggestions?$/i.test(option.name ?? "")) return false;
      return true;
    });
  }

  test("differential parity across Codex, Cloud v2, and name/category filters", () => {
    const corpus: Opt[] = [
      makeOpt("model", "Model", "model"),
      makeOpt("effort", "Effort", "thought_level"),
      makeOpt("collaboration_mode", "Collab", "collaboration_mode"),
      makeOpt("mode", "Mode", "mode"),
      makeOpt("cloud_size", "Machine size"),
      makeOpt("agent", "Agent"),
      makeOpt("ultracode", "Ultracode"),
      makeOpt("fast-mode", "Speed"),
      makeOpt("custom-fast-1", "Fast Mode"),
      makeOpt("custom-fast-2", "Enable FAST_MODE now"),
      makeOpt("custom-fast-3", "fast-mode"),
      makeOpt("custom-fast-4", "fastmode"),
      makeOpt("custom-fast-5", "fast--mode"),
      makeOpt("recap-1", "Session Recap"),
      makeOpt("recap-2", "session_recap"),
      makeOpt("recap-3", "SESSION-RECAP"),
      makeOpt("recap-4", "sessionrecap"),
      makeOpt("recap-5", "session recap extra"),
      makeOpt("sugg-1", "Prompt Suggestion"),
      makeOpt("sugg-2", "Prompt_Suggestions"),
      makeOpt("sugg-3", "prompt-suggestion"),
      makeOpt("sugg-4", "promptsuggestions"),
      makeOpt("sugg-5", "prompt  suggestions"),
      makeOpt("single", "Single", undefined, ["only"]),
      makeOpt("sandbox", "Sandbox"),
      makeOpt("verbosity", "Verbosity"),
    ];

    const summaries: Array<AcpmuxSnapshot["summary"]> = [
      undefined,
      { harness: "codex", configOptions: [] } as unknown as Summary,
      {
        harness: "Codex-cli",
        family: "other",
        modes: { availableModes: [{ id: "auto", name: "Auto" }] },
        configOptions: corpus,
      } as unknown as Summary,
      { harness: "custom", family: "CODEX_2", configOptions: corpus } as unknown as Summary,
      { harness: "cloud-v2", family: "claude", configOptions: corpus } as unknown as Summary,
      { harness: "claude", family: "claude", configOptions: corpus } as unknown as Summary,
    ];

    for (const s of summaries) {
      expect(extraConfigOptions(s)).toEqual(refExtraConfigOptions(s));
    }

    const opt = makeOpt("sandbox", "Sandbox", undefined, ["workspace", "full"]);
    expect(optionValueName(opt)).toBe("WORKSPACE");
    expect(optionValueName({ ...opt, currentValue: "unknown" })).toBe("unknown");
  });
});

describe("Wave 63C: imageLabel.ts", () => {
  const REF_PLACEHOLDER = /^(?:image|pasted ?(?:image|graphic)|untitled|file|blob)(?:[ _-]?\d+)?(?:\.[a-z0-9]{2,5})?$/i;

  test("differential parity for isPlaceholderImageName, imageLabel, and numberedImageLabels", () => {
    const names: Array<string | undefined> = [
      undefined,
      "",
      "   ",
      "\u00a0image.png\u00a0",
      "image.png",
      "IMAGE.PNG",
      "image-2.jpeg",
      "image_12.webp",
      "image 3.gif",
      "image123",
      "image_.png",
      "image.a",
      "image.abcdef",
      "Pasted Graphic",
      "pasted graphic 2.png",
      "pastedimage.png",
      "pasted  image.png",
      "Untitled",
      "untitled-4.jpg",
      "file",
      "file_9.png",
      "blob.png",
      "screenshot-2026.png",
      "architecture.png",
      "diagram.svg",
      "  real-name.png  ",
    ];
    for (const n of names) {
      const trimmed = n?.trim();
      const expected = !trimmed || REF_PLACEHOLDER.test(trimmed);
      expect(isPlaceholderImageName(n)).toBe(expected);
    }

    expect(imageLabel(stubTranslate, { name: "  diagram.png ", source: "Figma", width: 800, height: 600 })).toBe(
      "diagram.png",
    );
    expect(imageLabel(stubTranslate, { name: "image.png", source: " Safari ", width: 100, height: 200 })).toBe(
      "image.withSize(label=image.screenshotFrom(source=Safari),width=100,height=200)",
    );
    expect(
      numberedImageLabels(stubTranslate, [
        { name: "image.png", source: "Safari" },
        { name: "  cover.png  " },
        { name: "Pasted Graphic 2.png" },
      ]),
    ).toEqual([
      "image.screenshotFromNumbered(source=Safari,number=1)",
      "cover.png",
      "image.screenshotNumbered(number=2)",
    ]);
  });
});

describe("Wave 63C: conversation/agentNames.ts", () => {
  const refLooksLikeId = (value: string) => {
    const text = value.trim();
    return (
      /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(text) ||
      (/^[a-z]?[0-9a-f]{12,}$/i.test(text) && /\d/.test(text))
    );
  };

  test("differential parity for looksLikeId, shortId, agentNames, agentViews, recipientName", () => {
    const corpus = [
      "",
      "short",
      "a39e817af38ddf5e7",
      "  a39e817af38ddf5e7  ",
      "\u00a0a39e817af38ddf5e7\u00a0",
      "550e8400-e29b-41d4-a716-446655440000",
      "550E8400-E29B-41D4-A716-446655440000",
      "550e8400-e29b-41d4-a716-44665544000g",
      "abcdefabcdef",
      "a00000000000",
      "g00000000000",
      "g000000000000",
      "0123456789a",
      "0123456789ab",
      "Codebase Researcher",
      "team-reviewer",
    ];
    for (const sample of corpus) {
      expect(looksLikeId(sample)).toBe(refLooksLikeId(sample));
      const trimmed = sample.trim();
      expect(shortId(sample)).toBe(trimmed.length > 8 ? trimmed.slice(0, 8) : trimmed);
    }

    expect(agentNames([]).size).toBe(0);
    expect(agentViews([]).size).toBe(0);
    expect(agentNames([])).toBe(agentNames([]));

    const agents = [
      { id: "v1", agentId: "a39e817af38ddf5e7", task: "Check parity", name: "sub" },
      { id: "v2", agentId: "b39e817af38ddf5e7", task: "b39e817af38ddf5e7", name: "sub2" },
    ] as unknown as Subagent[];
    const names = agentNames(agents);
    const views = agentViews(agents);
    expect(names.get("a39e817af38ddf5e7")).toBe("Check parity");
    expect(names.has("b39e817af38ddf5e7")).toBe(false);
    expect(views.get("b39e817af38ddf5e7")).toBe("v2");
    expect(recipientName("a39e817af38ddf5e7", names)).toBe("Check parity");
    expect(recipientName("b39e817af38ddf5e7", names)).toBeUndefined();
    expect(recipientName("Reviewer", names)).toBe("Reviewer");
  });
});

describe("Wave 63C: composer/extensionChipModel.ts", () => {
  const refWithChipText = (text: string, caret: number, insert: string) => {
    const at = Math.max(0, Math.min(caret, text.length));
    const before = text.slice(0, at);
    const after = text.slice(at);
    const lead = before && !/\s$/.test(before) ? " " : "";
    const trail = after && !/^\s/.test(after) ? " " : "";
    const written = lead + insert + trail;
    return { text: before + written + after, caret: at + lead.length + insert.length + trail.length };
  };

  test("extensionChipsFrom deduplicates both small and >4 chip lists without spreading", () => {
    expect(extensionChipsFrom(null)).toEqual([]);
    expect(extensionChipsFrom({ chips: [] })).toEqual([]);
    const reply = {
      chips: [
        { app: "a", extension: "e", id: "1", label: "L1", detail: "D1", insert: "@1" },
        { app: "a", extension: "e", id: "1", label: "Dup", insert: "@dup" },
        { app: "a", extension: "e", id: "2", label: "L2", detail: "", insert: "@2" },
        { app: "a", extension: "e", id: "3", label: "L3", insert: "@3" },
        { app: "a", extension: "e", id: "4", label: "L4", insert: "@4" },
        { app: "a", extension: "e", id: "5", label: "L5", detail: "D5", insert: "@5" },
        { app: "a", extension: "e", id: "5", label: "Dup5", insert: "@dup5" },
        { app: "b", extension: "e", id: "5", label: "B5", insert: "@b5" },
        { app: "a", extension: "e", id: "", label: "Bad", insert: "@bad" },
      ],
    };
    const parsed = extensionChipsFrom(reply);
    expect(parsed.map((c) => `${c.app}:${c.id}`)).toEqual(["a:1", "a:2", "a:3", "a:4", "a:5", "b:5"]);
    expect("detail" in parsed[1]!).toBe(false);
    expect(parsed[0]!.detail).toBe("D1");
    expect(parsed[4]!.detail).toBe("D5");
  });

  test("withChipText differential parity across caret positions and Unicode whitespace", () => {
    const texts = ["", "hello", "hello world", "foo\tbar\nbaz", "alpha\u00a0beta"];
    const carets = [-5, 0, 1, 5, 6, 100];
    for (const t of texts) {
      for (const c of carets) {
        expect(withChipText(t, c, "@chip")).toEqual(refWithChipText(t, c, "@chip"));
      }
    }
  });
});

describe("Wave 63C: session-info/native/environment.ts", () => {
  test("builds full Cloud environment section with encoded branch URL, move state, card, repos, and grants", () => {
    const registered = new Map<string, () => void>();
    const actions = {
      runs: registered,
      add(id: string, fn: () => void) {
        registered.set(id, fn);
        return id;
      },
      run(id: string) {
        registered.get(id)?.();
      },
    } as unknown as NativeInfoActions;
    const input: EnvironmentInput = {
      summary: {
        sessionId: "s-1",
        hostKind: "cloud",
        host: "cloud-box",
        cwd: "/workspace/cmux",
        branch: "feat/foo bar/baz#1",
      } as unknown as EnvironmentInput["summary"],
      machineName: "cloud-box",
      peerKinds: { "cloud-box": "cloud" },
      repository: "manaflow-ai/cmux",
      machineMoves: true,
      cloud: {
        modes: ["auto", "local", "cloud"],
        setPin: () => {},
        move: {
          state: "failed",
          direction: "toLocal",
          to: "Local",
          from: "cloud-box",
          step: "copy",
          stepIndex: 1,
          stepCount: 3,
          reason: "network lost",
        } as unknown as NonNullable<EnvironmentInput["cloud"]>["move"],
        retry: () => {},
      } as unknown as EnvironmentInput["cloud"],
      machineCard: {
        model: {
          name: "cloud-box",
          status: "awake",
          specs: { cpus: 4, memoryGB: 16 },
          usage: {
            kind: "readings",
            load: { load: 0.5, cores: 4, fraction: 0.125 },
            memory: { freeGB: 10, totalGB: 16, fraction: 0.375 },
          },
        } as NonNullable<EnvironmentInput["machineCard"]>["model"],
        wake: () => {},
      },
      onShareScreen: () => {},
      screenShareKind: "view",
      screenShareNote: "Ready",
      cloudRepositoryAvailable: true,
      onOpenCloudEnvironment: () => {},
      onAddCloudRepository: () => {},
      attachedCloudRepos: [
        { repo: "manaflow-ai/cmux", folder: "/workspace/cmux" },
        { repo: "manaflow-ai/extra", folder: "/workspace/extra" },
      ],
      pendingCloudRepos: [{ repo: "manaflow-ai/docs", phase: "cloning", progress: { objects: 5, total_objects: 10 } }],
      onOpenFolder: () => {},
      onOpenUrl: (url) => {
        openedUrls.push(url);
      },
      remoteControl: { on: true, set: () => {} },
      grants: [{ id: "g1", label: "Read repo", onRemove: () => {} }],
    };
    const openedUrls: string[] = [];
    const section = environmentSection(input, actions, stubTranslate);
    expect(section).toBeDefined();
    const rowById = new Map(section!.rows.map((r) => [r.id, r]));
    expect(rowById.get("machine")?.menu?.map((m) => m.label)).toEqual(["machineChip.moveToLocal"]);
    expect(rowById.get("place-move")?.tone).toBe("failed");
    expect(rowById.get("place-move")?.subtitle).toContain("network lost");
    expect(rowById.get("machine-card")?.tone).toBe("done");
    expect(rowById.get("machine-card-load")?.meter).toBe(0.125);
    expect(rowById.get("machine-card-memory")?.meter).toBe(0.375);
    expect(rowById.get("cloud-repository:manaflow-ai/extra")?.detail).toBe("/workspace/extra");
    expect(rowById.get("cloud-pending:manaflow-ai/docs")?.subtitle).toBe("5/10");
    expect(rowById.get("grant:g1")?.title).toBe("Read repo");

    registered.get("environment.openBranch")?.();
    expect(openedUrls).toEqual(["https://github.com/manaflow-ai/cmux/tree/feat/foo%20bar/baz%231"]);
  });
});

describe("Wave 63C: conversation/taskLines.ts", () => {
  test("extracts, deduplicates, and invalidates cached sub-session starts when tool output updates", () => {
    const startTool: Record<string, unknown> = {
      id: "t1",
      title: "mcp__cmux__subsessions_start_session",
      kind: "other",
      status: "running",
      output: "",
    };
    const startTool2: Record<string, unknown> = {
      id: "t2",
      title: "mcp__cmux__subsessions_start_session",
      kind: "other",
      status: "completed",
      output: "Started sub-session Beta (sessionId sub-2)",
    };
    const dupTool: Record<string, unknown> = {
      id: "t3",
      title: "mcp__cmux__subsessions_start_session",
      kind: "other",
      status: "completed",
      output: "Started sub-session Beta Again (sessionId sub-2)",
    };
    const row1 = { id: "r1", kind: "activity", items: [{ kind: "tool", tool: startTool }] } as unknown as AcpmuxRow;
    const row2 = {
      id: "r2",
      kind: "activity",
      items: [
        { kind: "tool", tool: startTool2 },
        { kind: "tool", tool: dupTool },
      ],
    } as unknown as AcpmuxRow;
    const row3 = { id: "r3", kind: "assistant", text: "ok" } as unknown as AcpmuxRow;

    expect(startsTask(row1)).toBe(false);
    expect(startsTask(row2)).toBe(true);
    expect(startsTask(row3)).toBe(false);
    expect(startedTasks([row1, row2, row3])).toEqual([{ sessionId: "sub-2", name: "Beta" }]);

    // Mutate tool status & output to verify WeakMap cache invalidates cleanly.
    startTool.status = "completed";
    startTool.output = "Started sub-session Alpha (sessionId sub-1)";
    expect(startsTask(row1)).toBe(true);
    expect(startedTasks([row1, row2, row3])).toEqual([
      { sessionId: "sub-1", name: "Alpha" },
      { sessionId: "sub-2", name: "Beta" },
    ]);
  });
});

describe("Wave 63C: session-info/pullRequestDiff.ts", () => {
  const REF_PR =
    /^https:\/\/github\.com\/((?!-)[\w.-]{1,100})\/((?!-)[\w.-]{1,100})\/pull\/([1-9]\d{0,9})(?:\/[a-z]{1,20})?\/?$/;

  const refPullRequestDiffUrl = (url: string | undefined) => {
    const match = url ? REF_PR.exec(url) : null;
    if (!match) return undefined;
    const [, owner, repo, number] = match;
    if (/^\.+$/.test(owner!) || /^\.+$/.test(repo!)) return undefined;
    return `https://github.com/${owner}/${repo}/pull/${number}/files`;
  };

  test("differential parity across valid PR tabs, invalid edges, and length limits", () => {
    const urls: Array<string | undefined> = [
      undefined,
      "",
      "https://github.com/a/b/pull/1",
      "https://github.com/a/b/pull/1/",
      "https://github.com/a/b/pull/1/files",
      "https://github.com/a/b/pull/1/files/",
      "https://github.com/manaflow-ai/cmux/pull/91428/commits",
      "https://github.com/manaflow-ai/cmux/pull/91428/checks/",
      "https://github.com/manaflow-ai/cmux/pull/91428/FILES",
      `https://github.com/a/b/pull/1/${"a".repeat(20)}`,
      `https://github.com/a/b/pull/1/${"a".repeat(21)}`,
      "https://github.com/a/b/pull/0",
      "https://github.com/a/b/pull/1234567890",
      "https://github.com/a/b/pull/12345678901",
      "https://github.com/-bad/cmux/pull/12",
      "https://github.com/owner/-bad/pull/12",
      "https://github.com/./cmux/pull/12",
      "https://github.com/../cmux/pull/12",
      "https://github.com/owner/.../pull/12",
      "https://github.com/.hidden/repo/pull/12",
      `https://github.com/${"a".repeat(100)}/${"b".repeat(100)}/pull/5`,
      `https://github.com/${"a".repeat(101)}/repo/pull/5`,
      "https://github.com/manaflow-ai/cmux/pull/91428?w=1",
      "https://github.com/manaflow-ai/cmux/pull/91428#discussion",
      "https://github.com/manaflow-ai/cmux/issues/91428",
      "http://github.com/manaflow-ai/cmux/pull/91428",
      "https://example.com/manaflow-ai/cmux/pull/91428",
    ];
    for (const u of urls) {
      expect(pullRequestDiffUrl(u)).toBe(refPullRequestDiffUrl(u));
    }
  });
});
