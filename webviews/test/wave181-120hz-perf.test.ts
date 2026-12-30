import { describe, expect, test } from "bun:test";
import { retainedFoldCover, type RetainedFoldPath } from "../src/agent-session/acpmux/conversation/retainedFoldCover";
import { sendEntries, toolDuration, type ToolGroup } from "../src/agent-session/acpmux/conversation/toolGroups";
import { headerBreadcrumb, pullRequestOf } from "../src/agent-session/acpmux/header/headerState";
import { projectInboxRows } from "../src/agent-session/acpmux/conversation/laneNoticeBatches";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

const fakeNode = (label: string) => ({ label }) as unknown as HTMLElement;
const fakeT = (key: string, params?: Record<string, string | number>) =>
  params ? `${key}:${JSON.stringify(params)}` : key;

describe("Wave 181 120Hz perf regressions", () => {
  describe("retainedFoldCover", () => {
    test("shared monotone clock clips moving rows against lower movers and stationary obstacles", () => {
      const topNode = fakeNode("top");
      const midNode = fakeNode("mid");
      const staticNode = fakeNode("static");
      const groups: RetainedFoldPath[][] = [
        [
          {
            node: staticNode,
            from: 0,
            to: 0,
            height: 40,
            delay: 0,
            ms: 200,
            easing: "ease-out",
            mode: "end",
            clip: [],
            movable: false,
          },
        ],
        [
          {
            node: topNode,
            from: 20,
            to: 50,
            height: 60,
            delay: 0,
            ms: 200,
            easing: "ease-out",
            mode: "move",
            clip: [{ clipPath: "inset(0px -4096px 0px -4096px)" }, { clipPath: "inset(0px -4096px 0px -4096px)" }],
            movable: true,
          },
        ],
        [
          {
            node: midNode,
            from: 70,
            to: 90,
            height: 50,
            delay: 0,
            ms: 200,
            easing: "ease-out",
            mode: "move",
            clip: [],
            movable: true,
          },
        ],
      ];
      const out = retainedFoldCover(groups);
      const topEnv = out.get(topNode);
      expect(topEnv).toBeDefined();
      expect(topEnv!.duration).toBe(200);
      expect(topEnv!.easing).toBe("ease-out");
      expect(topEnv!.frames).toEqual([
        { clipPath: "inset(20px -4096px 10px -4096px)" },
        { clipPath: "inset(0px -4096px 20px -4096px)" },
      ]);
      expect(out.has(midNode)).toBe(false);
    });

    test("multi-clock 32-step subdivision handles overshooting cubic-bezier, linear() stops, jump, and snapshots", () => {
      const moverA = fakeNode("moverA");
      const moverB = fakeNode("moverB");
      const snap = fakeNode("snap");
      const groups: RetainedFoldPath[][] = [
        [
          {
            node: moverA,
            from: 100,
            to: 20,
            height: 80,
            delay: 0,
            ms: 200 + 40,
            easing: "cubic-bezier(0.34, 1.56, 0.64, 1)",
            mode: "move",
            clip: [
              { offset: 0, clipPath: "inset(4px -4096px 0px -4096px)" },
              { offset: 0.5, clipPath: "inset(2px -4096px 2px -4096px)", easing: "linear(0, 0.5 25% 50%, 1)" },
              { offset: 1, clipPath: "inset(0px -4096px 0px -4096px)" },
            ],
            movable: true,
          },
          {
            node: snap,
            from: 100,
            to: 100,
            height: 80,
            delay: 0,
            ms: 100 - 20,
            easing: "linear",
            mode: "start",
            clip: [],
            movable: true,
            snapshot: true,
          },
        ],
        [
          {
            node: moverB,
            from: 140,
            to: 60,
            height: 70,
            delay: 40,
            ms: 200,
            easing: "linear",
            mode: "jump",
            clip: [],
            movable: true,
          },
        ],
      ];
      const out = retainedFoldCover(groups);
      const envA = out.get(moverA);
      expect(envA).toBeDefined();
      expect(envA!.duration).toBe(200 + 40);
      expect(envA!.easing).toBe("linear");
      expect(envA!.frames.length).toBe(34);
      expect(envA!.frames[0]!.offset).toBe(0);
      expect(envA!.frames[33]).toEqual({ offset: 1, clipPath: "inset(0px -4096px 0px -4096px)" });
    });

    test("returns empty map when no movable paths exist", () => {
      const out = retainedFoldCover([
        [
          {
            node: fakeNode("onlyStatic"),
            from: 0,
            to: 0,
            height: 30,
            delay: 0,
            ms: 100,
            easing: "linear",
            mode: "end",
            clip: [],
            movable: false,
          },
        ],
      ]);
      expect(out.size).toBe(0);
    });
  });

  describe("toolGroups", () => {
    test("sendEntries flattens lone sends and sendGroup entries in order", () => {
      type SendGroupEntry = Extract<ToolGroup, { type: "send" }>;
      const itemA = { id: "a", kind: "tool" } as unknown as SendGroupEntry["item"];
      const mkSend = (target: string, body: string): SendGroupEntry => ({
        type: "send",
        item: itemA,
        send: { target, body } as unknown as SendGroupEntry["send"],
      });
      const send1 = mkSend("lane-a", "hi");
      const send2 = mkSend("lane-b", "there");
      const send3 = mkSend("lane-c", "done");
      const groups: ToolGroup[] = [
        { type: "item", item: itemA },
        send1,
        { type: "sendGroup", items: [itemA], entries: [send2, send3] },
      ];
      expect(sendEntries(groups)).toEqual([send1, send2, send3]);
    });

    test("toolDuration formats hour combinations without array churn", () => {
      type ToolArg = Parameters<typeof toolDuration>[1];
      const mkTool = (ms: number) =>
        ({ startedAt: 1000, endedAt: 1000 + ms, status: "completed" }) as unknown as ToolArg;
      expect(toolDuration(fakeT, mkTool(3600_000))).toBe("1h");
      expect(toolDuration(fakeT, mkTool(3660_000))).toBe("1h 1m");
      expect(toolDuration(fakeT, mkTool(3665_000))).toBe("1h 1m 5s");
      expect(toolDuration(fakeT, mkTool(3605_000))).toBe("1h 5s");
    });
  });

  describe("headerState", () => {
    test("pullRequestOf validates headSha and filters checkList entries cleanly", () => {
      const sha = "a".repeat(40);
      const pr = pullRequestOf({
        url: "https://github.com/manaflow-ai/cmux/pull/91640",
        number: 91640,
        title: "Wave 180",
        headSha: sha,
        state: "open",
        review: "APPROVED",
        mergeable: "CLEAN",
        checkList: [
          { name: "linux", state: "pass", url: "https://github.com/run/1", onBase: true },
          { name: 123, state: "pass" },
          { name: "lint", state: "pass", url: "http://insecure.example" },
        ],
        checks: { state: "pass", passed: 2, total: 2, failingOnBase: 0 },
      });
      expect(pr).toEqual({
        url: "https://github.com/manaflow-ai/cmux/pull/91640",
        number: 91640,
        title: "Wave 180",
        headSha: sha,
        state: "open",
        review: "APPROVED",
        mergeable: "CLEAN",
        checkList: [
          { name: "linux", state: "pass", url: "https://github.com/run/1", onBase: true },
          { name: "lint", state: "pass" },
        ],
        checks: { state: "pass", passed: 2, total: 2, failingOnBase: 0 },
      });
      expect(pullRequestOf({ url: "http://bad", number: 1 })).toBeUndefined();
    });

    test("headerBreadcrumb extracts folder basename without split arrays", () => {
      expect(headerBreadcrumb({ cwd: "/Users/cmux/Projects/cmux", branch: "feat-cmux-next" })).toEqual([
        "cmux",
        "feat-cmux-next",
      ]);
      expect(headerBreadcrumb({ cwd: "/" })).toEqual([]);
    });
  });

  describe("laneNoticeBatches", () => {
    test("projectInboxRows merges consecutive delivered messages and reuses WeakMap cache", () => {
      const mkMsg = (id: string, sender: string, text: string, threadId: string): AcpmuxRow =>
        ({
          id,
          kind: "user",
          text,
          version: 1,
          inboxDelivery: true,
          incoming: {
            kind: "message",
            message: {
              name: sender,
              text,
              raw: text,
              threadId,
              fromPerson: false,
            },
          },
        }) as unknown as AcpmuxRow;
      const r1 = mkMsg("m1", "worker-a", "first", "t1");
      const r2 = mkMsg("m2", "worker-b", "second", "t2");
      const out1 = projectInboxRows([r1, r2]);
      const out2 = projectInboxRows([r1, r2]);
      expect(out1.length).toBe(1);
      expect(out1[0]!.text).toBe("first\nsecond");
      expect(out1[0]!.joined).toEqual(["m1", "m2"]);
      expect(out1[0]!.laneNoticeBatch?.threads).toEqual([
        { id: "t1", sender: "worker-a" },
        { id: "t2", sender: "worker-b" },
      ]);
      expect(out2[0]).toBe(out1[0]);
    });
  });
});
