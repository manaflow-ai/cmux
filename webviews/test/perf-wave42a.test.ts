import { describe, expect, test } from "bun:test";
import { parseWebRoute, webRoutePath } from "../src/web-host/route";
import { workflowFromWire } from "../src/agent-session/acpmux/summary/workflow";
import { mergeModelCatalog, modelLabel, sessionModels } from "../src/agent-session/acpmux/modelCatalog";
import {
  canApprove,
  evidenceReady,
  initialBoard,
  reduceBoard,
  selectedAttempt,
  type RunAttempt,
  type RunBoardSnapshot,
} from "../src/agent-session/acpmux/run-board/model";
import {
  backgroundNoticeLabel,
  backgroundTask,
  compactionOf,
  offerResult,
  sessionOffer,
  stillRunning,
} from "../src/agent-session/acpmux/direct/sessionUpdates";
import {
  MAX_EXTRA_FOLDERS,
  addExtraFolder,
  draftFolders,
  extraFolderName,
  extraFoldersParam,
  isExtraFolderPath,
  ownMachineFolders,
  removeExtraFolder,
  summaryExtraFolders,
  trimFolder,
} from "../src/agent-session/acpmux/extraFolders";
import {
  askOnSingleCard,
  cardTakesShortcuts,
  heldOnCard,
  permissionKeys,
  permissionOption,
} from "../src/agent-session/acpmux/permissionKeys";
import {
  lacksImageBytes,
  ownQueue,
  queuedAttachments,
  queuedMessageRows,
  queuedPromptRestore,
  systemQueue,
} from "../src/agent-session/acpmux/conversation/queuedMessages";

describe("Wave 42A: web-host/route.ts", () => {
  const machineId = `machine_${"a1b2c3d4".repeat(4)}`;
  const wsId = `ws_${"deadbeef".repeat(4)}`;

  test("parses agent, workspace, and deeplink routes with queries, fragments, and HTML &amp;", () => {
    expect(parseWebRoute(`  /m/dev-box/agent/claude/sess-1/?message=m_1&other=2#top  `)).toEqual({
      ok: true,
      route: { kind: "agent", machine: { name: "dev-box" }, harness: "claude", session: "sess-1", message: "m_1" },
    });
    expect(parseWebRoute(`/m/${machineId}/ws/${wsId}#section`)).toEqual({
      ok: true,
      route: { kind: "workspace", machine: { id: machineId }, workspace: wsId },
    });
    expect(
      parseWebRoute(
        `/deeplink/agent?harness=codex&amp;session=s:1&amp;machine=${machineId}&amp;host=ignored-host&amp;message=msg-7`,
      ),
    ).toEqual({
      ok: true,
      route: {
        kind: "agent",
        machine: { id: machineId },
        harness: "codex",
        session: "s:1",
        message: "msg-7",
      },
    });
    // &amp;amp; becomes &amp; then splits to "amp;" pair (matches replace(/&amp;/g, "&")).
    expect(parseWebRoute("/deeplink/agent?harness=claude&amp;amp;session=s1")).toEqual({
      ok: false,
      error: "link",
    });
    expect(parseWebRoute("/deeplink/agent?&amp;harness=claude&amp;&amp;session=s1&host=mac-1")).toEqual({
      ok: true,
      route: { kind: "agent", machine: { name: "mac-1" }, harness: "claude", session: "s1" },
    });
  });

  test("handles percent-encoded keys/values, duplicates, bad escapes, and invalid paths", () => {
    expect(parseWebRoute("/deeplink/agent?%68arness=claude&session=s%3A1&message=m%2D9")).toEqual({
      ok: true,
      route: { kind: "agent", harness: "claude", session: "s:1", message: "m-9" },
    });
    // Duplicate message drops message; duplicate harness fails link.
    expect(parseWebRoute("/m/box/agent/claude/s1?message=a&message=b")).toEqual({
      ok: true,
      route: { kind: "agent", machine: { name: "box" }, harness: "claude", session: "s1" },
    });
    expect(parseWebRoute("/deeplink/agent?harness=claude&harness=codex&session=s1")).toEqual({
      ok: false,
      error: "link",
    });
    expect(parseWebRoute("/m/box/agent/claude/%E0%A4%A")).toEqual({ ok: false, error: "session" });
    expect(parseWebRoute("/m/box/agent/claude/..")).toEqual({ ok: false, error: "session" });
    expect(parseWebRoute("/m/machine_short/ws/ws_1")).toEqual({ ok: false, error: "machine" });
    expect(parseWebRoute("/m/box/agent/claude/s1/extra")).toEqual({ ok: false, error: "not-a-route" });
    expect(parseWebRoute("/m/box/ws/" + wsId + "/extra")).toEqual({ ok: false, error: "not-a-route" });
    expect(parseWebRoute("/m/box/agent/claude/s 1")).toEqual({ ok: false, error: "not-a-route" });
    expect(parseWebRoute("/m/")).toEqual({ ok: false, error: "not-a-route" });
    expect(parseWebRoute("/m//")).toEqual({ ok: false, error: "machine" });
    const roundTrip = parseWebRoute(`/m/${machineId}/agent/claude/s1?message=m1`);
    expect(roundTrip.ok && webRoutePath(roundTrip.route)).toBe(`/m/${machineId}/agent/claude/s1?message=m1`);
  });
});

describe("Wave 42A: summary/workflow.ts", () => {
  const validWire = () => ({
    id: "wf-1",
    title: "  Deploy  ",
    state: "running",
    phase: "p1",
    elapsedMs: 500,
    tokens: 1200,
    large: true,
    selectedAgentId: "a1",
    agents: [
      {
        id: "a1",
        name: "Builder",
        state: "running",
        doing: "compiling",
        effort: "high",
        tokens: 800,
        transcriptRowId: "r1",
      },
      { id: "a2", name: "Tester", state: "pending" },
    ],
    phases: [
      { id: "p1", name: "Build", state: "running", agentIds: ["a1"] },
      { id: "p2", name: "Test", state: "pending", agentIds: ["a2"] },
    ],
  });

  test("parses valid wire summaries and preserves untrimmed non-blank strings", () => {
    const parsed = workflowFromWire(validWire());
    expect(parsed).toEqual({
      id: "wf-1",
      title: "  Deploy  ",
      state: "running",
      phase: "p1",
      elapsedMs: 500,
      tokens: 1200,
      large: true,
      selectedAgentId: "a1",
      agents: [
        {
          id: "a1",
          name: "Builder",
          state: "running",
          doing: "compiling",
          effort: "high",
          tokens: 800,
          transcriptRowId: "r1",
        },
        { id: "a2", name: "Tester", state: "pending" },
      ],
      phases: [
        { id: "p1", name: "Build", state: "running", agentIds: ["a1"] },
        { id: "p2", name: "Test", state: "pending", agentIds: ["a2"] },
      ],
    });
  });

  test("rejects malformed optional own-properties, duplicate/unassigned agents, unicode whitespace, and bad phase selection", () => {
    expect(workflowFromWire({ ...validWire(), title: "\u00A0\u2003" })).toBeUndefined();
    expect(workflowFromWire({ ...validWire(), phase: undefined })).toBeUndefined();
    expect(workflowFromWire({ ...validWire(), elapsedMs: -1 })).toBeUndefined();
    expect(workflowFromWire({ ...validWire(), tokens: 1.5 })).toBeUndefined();
    expect(workflowFromWire({ ...validWire(), large: "yes" })).toBeUndefined();
    expect(workflowFromWire({ ...validWire(), selectedAgentId: "a2" })).toBeUndefined();

    const dupInPhase = validWire();
    dupInPhase.phases[0]!.agentIds = ["a1", "a1"];
    expect(workflowFromWire(dupInPhase)).toBeUndefined();

    const dupAcrossPhases = validWire();
    dupAcrossPhases.phases[1]!.agentIds = ["a1", "a2"];
    expect(workflowFromWire(dupAcrossPhases)).toBeUndefined();

    const missingAgent = validWire();
    missingAgent.phases[1]!.agentIds = [];
    expect(workflowFromWire(missingAgent)).toBeUndefined();

    const undefDoing = validWire();
    (undefDoing.agents[1] as Record<string, unknown>).doing = undefined;
    expect(workflowFromWire(undefDoing)).toBeUndefined();
  });
});

describe("Wave 42A: modelCatalog.ts", () => {
  test("merges probed models, topModels, checking/refusal/signIn flags, and ignores peer entries", () => {
    const names = {
      harnesses: [
        { id: "claude", name: "Claude", models: [{ id: "default", name: "Default" }], checking: true },
        { id: "codex", name: "Codex", models: [{ id: "gpt-5", name: "GPT-5" }] },
        { id: "gemini", name: "Gemini", models: [], probeError: "old error" },
        { id: "opencode", name: "OpenCode", models: [] },
        { id: "cursor", name: "Cursor", models: [], checking: true },
      ],
    };
    const probed = {
      harnesses: [
        {
          harness: "claude",
          models: [{ id: "opus-5", name: "Opus 5" }],
          topModels: ["opus-5"],
        },
        {
          harness: "claude",
          peer: "remote-1",
          models: [{ id: "peer-model", name: "Peer" }],
          probeError: "peer refusal should be ignored",
        },
        {
          harness: "codex",
          models: [{ id: "other", name: "Other" }],
          topModels: ["gpt-5", 123],
          probeChecking: true,
        },
        {
          harness: "gemini",
          probeSignIn: true,
        },
        {
          harness: "opencode",
          probeError: "rate limited",
          probeErrorConfirmed: true,
          probeSignIn: true,
        },
        {
          harness: "cursor",
          probeSignIn: true,
        },
      ],
    };
    const merged = mergeModelCatalog(names, probed);
    const byId = new Map(merged.map((h) => [h.id, h]));

    expect(byId.get("claude")?.models.map((m) => m.id)).toEqual(["opus-5"]);
    expect(byId.get("claude")?.topModels).toEqual(["opus-5"]);
    expect("checking" in byId.get("claude")!).toBe(false);

    // Local non-default models kept; non-string topModels rejected; probeChecking applied.
    expect(byId.get("codex")?.models.map((m) => m.id)).toEqual(["gpt-5"]);
    expect(byId.get("codex")?.topModels).toBeUndefined();
    expect(byId.get("codex")?.checking).toBe(true);

    // Existing probeFailed gains signInRefusal.
    expect(byId.get("gemini")?.unavailable).toBe("old error");
    expect(byId.get("gemini")?.signInRefusal).toBe(true);

    // Probed refusal sets unavailable, probeFailed, refusalConfirmed, signInRefusal.
    expect(byId.get("opencode")?.unavailable).toBe("rate limited");
    expect(byId.get("opencode")?.probeFailed).toBe(true);
    expect(byId.get("opencode")?.refusalConfirmed).toBe(true);
    expect(byId.get("opencode")?.signInRefusal).toBe(true);

    // probeSignIn without refusal clears checking.
    expect("checking" in byId.get("cursor")!).toBe(false);
    expect(byId.get("cursor")?.signInRefusal).toBe(true);
  });

  test("sessionModels resolves catalog models or configOptions fallback and modelLabel truncates long reasons", () => {
    const longReason = "x".repeat(80);
    expect(modelLabel({ id: "m1", name: "Model 1", unavailable: longReason })).toBe(
      `Model 1 · unavailable: ${"x".repeat(59)}…`,
    );
    const catalog = mergeModelCatalog(
      { harnesses: [{ id: "claude", name: "Claude", models: [{ id: "m1", name: "M1" }] }] },
      undefined,
    );
    expect(sessionModels(catalog, { harness: "claude", configOptions: [] })).toEqual([{ id: "m1", name: "M1" }]);
    expect(
      sessionModels(catalog, {
        harness: "unknown",
        configOptions: [
          {
            id: "model",
            name: "Model",
            category: "model",
            currentValue: "fallback-1",
            options: [{ value: "fallback-1", name: "" }],
          },
        ],
      }),
    ).toEqual([{ id: "fallback-1", name: "fallback-1" }]);
  });
});

describe("Wave 42A: run-board/model.ts", () => {
  const mkAttempt = (id: string, digests: [string, string, string]): RunAttempt => ({
    id,
    label: id,
    direction: "fast",
    worker: "w1",
    sessionId: "s1",
    state: "completed",
    activity: "done",
    build: "passed",
    tests: { passed: 10, failed: 0 },
    artifacts: [
      { id: "a1", name: "shot", kind: "screenshot", digest: digests[0], verified: true },
      { id: "a2", name: "rec", kind: "recording", digest: digests[1], verified: true },
      { id: "a3", name: "patch", kind: "patch", digest: digests[2], verified: true },
    ],
    rows: [],
  });

  test("evidenceReady validates all 3 kinds and rejects missing/unverified/empty digests", () => {
    const ok = mkAttempt("att-1", ["d1", "d2", "d3"]);
    expect(evidenceReady(ok)).toBe(true);
    expect(evidenceReady({ ...ok, artifacts: ok.artifacts.slice(0, 2) })).toBe(false);
    expect(
      evidenceReady({
        ...ok,
        artifacts: [...ok.artifacts, { id: "a4", name: "extra", kind: "patch", digest: "", verified: true }],
      }),
    ).toBe(false);
  });

  test("evidenceKey/evidenceMatches are collision-free with delimiter characters and cursors compare accurately", () => {
    const snapA: RunBoardSnapshot = {
      id: "run|1:a",
      title: "T",
      intent: "I",
      source: "s",
      cursor: "0009007199254740993",
      attempts: [mkAttempt("att|1", ["a|b:1", "c", "d"]), mkAttempt("att-2", ["x", "y", "z"])],
    };
    const reviewed = reduceBoard(initialBoard(snapA), { type: "review", checked: true });
    expect(selectedAttempt(reviewed)?.id).toBe("att|1");
    expect(canApprove(reviewed)).toBe(true);

    // Crafted collision attempt with shifted delimiter boundaries must NOT match.
    const crafted: RunBoardSnapshot = {
      ...snapA,
      attempts: [mkAttempt("att|1", ["a", "b:1|c", "d"])],
    };
    expect(canApprove({ ...reviewed, snapshot: crafted })).toBe(false);

    // Approve succeeds once, then blocks re-approval.
    const approved = reduceBoard(reviewed, { type: "approve" });
    expect(approved.approval?.digests).toEqual(["a|b:1", "c", "d"]);
    expect(canApprove(approved)).toBe(false);

    // Older cursor (even without leading zeros) is rejected; equal cursor keeps approval; newer clears it.
    expect(reduceBoard(approved, { type: "receive", snapshot: { ...snapA, cursor: "9007199254740992" } })).toBe(
      approved,
    );
    const same = reduceBoard(approved, { type: "receive", snapshot: { ...snapA, cursor: "0009007199254740993" } });
    expect(same.approval).toEqual(approved.approval);
    const newer = reduceBoard(approved, { type: "receive", snapshot: { ...snapA, cursor: "9007199254740994" } });
    expect(newer.approval).toBeUndefined();
    expect(newer.reviewed).toBeUndefined();

    // Non-decimal BigInt fallback (negative/hex cursors).
    const negInit = initialBoard({ ...snapA, cursor: "-5" });
    expect(reduceBoard(negInit, { type: "receive", snapshot: { ...snapA, cursor: "-10" } })).toBe(negInit);
    expect(reduceBoard(negInit, { type: "receive", snapshot: { ...snapA, cursor: "-1" } }).snapshot.cursor).toBe("-1");
  });
});

describe("Wave 42A: direct/sessionUpdates.ts", () => {
  test("parses compaction, offer, offerResult, backgroundTask, and backgroundNoticeLabel edge cases", () => {
    expect(stillRunning({ state: "running", reason: "auto", inferred: true }, { state: "running" })).toEqual({
      state: "running",
      reason: "auto",
    });
    expect(stillRunning({ state: "running", reason: "auto" }, { state: "running", trigger: "manual" })).toEqual({
      state: "running",
      reason: "auto",
      trigger: "manual",
    });

    expect(
      compactionOf({ state: "failed", trigger: "auto", error: "  OOM  ", preTokens: 500, postTokens: Number.NaN }),
    ).toEqual({
      state: "failed",
      trigger: "auto",
      error: "OOM",
      preTokens: 500,
    });
    expect(compactionOf({ state: "unknown" })).toBeUndefined();

    expect(
      sessionOffer({
        offerId: "o1",
        title: "Fix",
        prompt: "Do it",
        cwd: "/repo",
        worktree: true,
        harness: "claude",
        model: "opus",
        groupId: "g1",
      }),
    ).toEqual({
      offerId: "o1",
      title: "Fix",
      prompt: "Do it",
      cwd: "/repo",
      worktree: true,
      harness: "claude",
      model: "opus",
      groupId: "g1",
    });
    expect(sessionOffer({ offerId: "o1", title: "", prompt: "p", cwd: "/r" })).toBeUndefined();

    expect(
      offerResult({
        _meta: { provenance: { kind: "offer_result", offerId: "o1", childSessionId: "c1", title: "Done" } },
      }),
    ).toEqual({ offerId: "o1", childSessionId: "c1", title: "Done" });
    expect(offerResult({ _meta: { provenance: { kind: "other" } } })).toBeUndefined();

    const task = backgroundTask(
      {
        toolCallId: "t1",
        command: "bun test",
        state: "completed",
        subagentTitle: "  Worker  ",
        description: "  Run suite  ",
        startedAt: 10,
        exitCode: 0,
        summary: 'Background command "bun test "all"" completed (exit code 0)',
      },
      99,
    );
    expect(task).toEqual({
      toolCallId: "t1",
      command: "bun test",
      state: "completed",
      ownerTitle: "Worker",
      description: "Run suite",
      startedAt: 10,
      endedAt: 99,
      summary: 'Background command "bun test "all"" completed (exit code 0)',
      exitCode: 0,
    });
    expect(backgroundNoticeLabel(task!)).toBe('bun test "all"');
    expect(
      backgroundNoticeLabel({
        toolCallId: "t2",
        command: "",
        state: "failed",
        summary: 'Background command "build" failed with exit code -1',
      }),
    ).toBe("build");
    expect(
      backgroundNoticeLabel({
        toolCallId: "t3",
        command: "",
        state: "stopped",
        summary: 'Background command "watch" was stopped',
      }),
    ).toBe("watch");
    expect(
      backgroundNoticeLabel({
        toolCallId: "t4",
        command: "",
        state: "completed",
        summary: 'Background command "line1\nline2" completed',
      }),
    ).toBeUndefined();
    expect(
      backgroundNoticeLabel({
        toolCallId: "t5",
        command: "",
        state: "completed",
        summary: 'Background command "bad" completed (exit code )',
      }),
    ).toBeUndefined();
    expect(
      backgroundNoticeLabel({
        toolCallId: "t6",
        command: "",
        state: "failed",
        summary: 'Background command "mismatch" completed (exit code 0)',
      }),
    ).toBeUndefined();
  });
});

describe("Wave 42A: extraFolders.ts", () => {
  test("normalizes, deduplicates, caps, and preserves identity on clean lists", () => {
    expect(trimFolder("  ///  ")).toBe("/");
    expect(trimFolder("   ")).toBe("");
    expect(trimFolder("/a/b///")).toBe("/a/b");
    expect(trimFolder("/a/b")).toBe("/a/b");
    expect(isExtraFolderPath("/")).toBe(false);
    expect(isExtraFolderPath("/a\0b")).toBe(false);
    expect(isExtraFolderPath("/a/b/")).toBe(true);

    const base = ["/a", "/b"];
    expect(addExtraFolder(base, "/a/")).toBe(base);
    expect(addExtraFolder(base, "/c", "/c/")).toBe(base);
    expect(addExtraFolder(base, "/c/")).toEqual(["/a", "/b", "/c"]);
    expect(removeExtraFolder(base, "/missing")).toBe(base);
    expect(removeExtraFolder(["/a", "/b", "/a"], "/a/")).toEqual(["/b"]);

    // Large list exercises Set dedup path + MAX_EXTRA_FOLDERS cap.
    const many = Array.from({ length: 80 }, (_, i) => `/dir/${i % 70}/`);
    const param = extraFoldersParam(many, "/dir/0/");
    expect(param?.length).toBe(MAX_EXTRA_FOLDERS);
    expect(param?.includes("/dir/0")).toBe(false);
    expect(param?.[0]).toBe("/dir/1");

    const clean = ["/x", "/y"];
    expect(summaryExtraFolders(clean)).toBe(clean);
    expect(summaryExtraFolders(["/x", "", 42, "/y"])).toEqual(["/x", "/y"]);
    expect(summaryExtraFolders(["", null])).toBeUndefined();

    expect(extraFolderName("/Users/dev/cmux///")).toBe("cmux");
    expect(extraFolderName("/")).toBe("/");
    expect(draftFolders({ machine: "m1", folders: clean }, "m1")).toBe(clean);
    expect(draftFolders({ machine: "m1", folders: clean }, "m2")).toEqual([]);
    expect(ownMachineFolders({ machine: "cloud-1", folders: clean }, "cloud-1")).toEqual({
      machine: "local",
      folders: clean,
    });
  });
});

describe("Wave 42A: permissionKeys.ts", () => {
  test("assigns y/a/n and 1..9 in option order including duplicate-ID priority edge cases", () => {
    const opts = [
      { id: "allow_always", name: "Allow ALWAYS", allow: true },
      { id: "allow_once", name: "Allow", allow: true },
      { id: "reject_once", name: "Deny", allow: false },
      { id: "reject_always", name: "Always deny", allow: false },
    ];
    const keys = permissionKeys(opts);
    expect([...keys.entries()]).toEqual([
      ["allow_always", "a"],
      ["allow_once", "y"],
      ["reject_once", "n"],
      ["reject_always", "4"],
    ]);
    expect(permissionOption(opts, keys, "2")?.id).toBe("allow_once");
    expect(permissionOption(opts, keys, "a")?.id).toBe("allow_always");
    expect(permissionOption(opts, keys, "0")).toBeUndefined();

    // Duplicate ID where "always" precedes "once": "y" must still win over "a".
    const dupOpts = [
      { id: "dup", name: "Allow always", allow: true },
      { id: "dup", name: "Allow once", allow: true },
      { id: "other_always", name: "Allow always 2", allow: true },
    ];
    const dupKeys = permissionKeys(dupOpts);
    expect([...dupKeys.entries()]).toEqual([
      ["dup", "y"],
      ["other_always", "a"],
    ]);

    const groups = {
      supported: true,
      groups: [
        {
          groupId: "g1",
          state: "pending" as const,
          items: [{ permissionId: "p1", state: "pending" as const }],
        },
      ],
    } as never;
    expect(cardTakesShortcuts(groups)).toBe(false);
    expect(askOnSingleCard({ pending: true, permissionId: "p1", groupId: "g1" }, groups)).toBe(false);
    expect(askOnSingleCard({ pending: true, permissionId: "p2", groupId: "g1" }, groups)).toBe(true);
    const held = { pending: true, permissionId: "p1" };
    expect(heldOnCard(held, undefined, groups)).toBe(held);
  });
});

describe("Wave 42A: conversation/queuedMessages.ts", () => {
  test("ownQueue, systemQueue, queuedMessageRows identity preservation, and queuedPromptRestore O(N) companions", async () => {
    const userOnly: any[] = [{ id: "u1", prompt: "hello" }];
    expect(ownQueue(userOnly)).toBe(userOnly);

    const agentEntry: any = {
      id: "a1",
      prompt: "from agent",
      message: { name: "Worker", text: "from agent", raw: "from agent" },
    };
    const guestEntry: any = {
      id: "g1",
      prompt: "guest ask",
      awaitingOwner: true,
      revision: 2,
      author: { id: "guest:1", name: "Guest" },
    };
    const sysEntry: any = { id: "s1", prompt: "digest", system: { kind: "digest" } };
    const mixed: any[] = [userOnly[0], agentEntry, sysEntry, guestEntry];

    expect(ownQueue(mixed)).toEqual([userOnly[0]]);
    expect(systemQueue(mixed)).toEqual([sysEntry]);

    const rows1 = queuedMessageRows(mixed);
    expect(rows1.length).toBe(2);
    expect(rows1[0]?.queuedMessage?.lead).toBe(true);
    expect(rows1[1]?.queuedMessage?.held).toBe(true);
    expect(rows1[1]?.queuedMessage?.revision).toBe(2);
    // Unchanged queue returns identical array reference.
    expect(queuedMessageRows(mixed, rows1)).toBe(rows1);
    // Shrinking queue slices cleanly and keeps row identity.
    const rowsShrunk = queuedMessageRows([agentEntry], rows1);
    expect(rowsShrunk.length).toBe(1);
    expect(rowsShrunk[0]).toBe(rows1[0]);

    const atts = await queuedAttachments([
      { id: "i1", name: "a.png", mimeType: "image/png", src: "data:image/png;base64,QUFB" },
    ]);
    expect(atts).toEqual([{ id: "i1", kind: "image", name: "a.png", mimeType: "image/png", size: 0, data: "QUFB" }]);
    expect(lacksImageBytes(atts)).toBe(false);
    expect(lacksImageBytes([{ id: "i2", kind: "image", name: "b.png", mimeType: "image/png", size: 0 }])).toBe(true);

    const restored = await queuedPromptRestore({
      id: "q1",
      prompt: "fallback",
      images: [
        { id: "extra", name: "extra.png", mimeType: "image/png", src: "data:image/png;base64,QkJC" },
        { id: "img-0", name: "shot.png", mimeType: "image/png", src: "data:image/png;base64,Q0ND" },
      ],
      inlineParts: [
        { kind: "text", text: "Inspect " },
        { kind: "image", id: "img-0", blockIndex: 0, mimeType: "image/png", placed: true },
        { kind: "file", companionOf: 0, name: "first.png", uri: "file:///tmp/first.png" },
        { kind: "file", companionOf: 0, name: "second.png", uri: "file:///tmp/second.png" },
        { kind: "pasted", name: "note.txt", text: "abc", placed: true },
      ] as any,
    });
    expect(restored.unavailable).toBeUndefined();
    expect(restored.attachments.map((a) => a.id)).toEqual(["extra", "img-0", "queued-q1-4"]);
    expect(restored.attachments[1]).toMatchObject({
      id: "img-0",
      originalPath: "/tmp/first.png",
      originalName: "first.png",
      data: "Q0ND",
    });
  });
});
