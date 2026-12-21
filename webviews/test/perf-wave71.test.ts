import { describe, expect, test } from "bun:test";
import { attachmentPath, fileSizeLabel } from "../src/agent-session/acpmux/fileAttachmentModel";
import { peelEnvelope, toolResult } from "../src/agent-session/acpmux/conversation/toolResult";
import { answerProblems, reply, type AgentQuestion, type Answer } from "../src/agent-session/acpmux/question/model";
import { laneNotice, type LaneNoticePayload } from "../src/agent-session/acpmux/conversation/laneReport";
import { sentVideosOf, withoutRepeatedVideos } from "../src/agent-session/acpmux/conversation/sentVideos";
import { changesStatus } from "../src/agent-session/acpmux/session-info/changesStatus";
import { agentMessage, messageDelivery } from "../src/agent-session/acpmux/conversation/agentMessages";
import type { AcpmuxRow, PromptContentPart } from "../src/agent-session/acpmux/model";
import type { PullRequestAnswer } from "../src/agent-session/acpmux/chips/pullRequestStore";

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("perf-wave71: acpmux/fileAttachmentModel", () => {
  function refAttachmentPath(uri: string | undefined): string | undefined {
    if (!uri?.startsWith("file://")) return undefined;
    try {
      return decodeURIComponent(new URL(uri).pathname);
    } catch {
      return uri.slice(7);
    }
  }

  test("attachmentPath fast path matches URL + decodeURIComponent across edge cases and tricky URIs", () => {
    const cases: Array<string | undefined> = [
      undefined,
      "",
      "https://example.com/a.txt",
      "file://",
      "file:///",
      "file:////double/slash.txt",
      "file:///tmp/demo.mov",
      "file:///Users/alice/my-repo/src/index.test.ts",
      "file:///Users/alice/.env",
      "file:///Users/alice/...",
      "file:///Users/alice/a..b/c.d",
      "file:///Users/alice/a/./b",
      "file:///Users/alice/a/../b",
      "file:///Users/alice/a/.",
      "file:///Users/alice/a/..",
      "file:///tmp/with%20space/file%231.mov",
      "file:///tmp/with space/raw.mov",
      "file:///tmp/query?foo=1",
      "file:///tmp/hash#frag",
      "file:///tmp/back\\slash.txt",
      "file:///c:/windows/path.txt",
      "file:///c|/windows/pipe.txt",
      "file:///tmp/café/vidéo.mp4",
      "file:///tmp/bad%FFescape.txt",
      "file:///tmp/brace{1}.txt",
      "file://remotehost/share/file.txt",
      "file:///tmp/a//b/c.txt",
      "file:///tmp/a/b/",
    ];
    for (const uri of cases) {
      expect(attachmentPath(uri)).toBe(refAttachmentPath(uri));
    }
    expect(fileSizeLabel(1536, "en-US")).toBeTruthy();
  });
});

describe("perf-wave71: conversation/toolResult", () => {
  test("peelEnvelope and toolResult strip approved images in exact allowed order without O(N^2) dedup regressions", () => {
    const blocks = Array.from({ length: 4 }, (_, i) => ({
      type: "image",
      mimeType: "image/png",
      data: `DATA_${i}`,
    }));
    const payload = JSON.stringify({
      content: [...blocks, { type: "text", text: "summary text" }],
    });
    const res = toolResult(payload, undefined, true);
    expect(res.text).toBe("summary text");
    expect(res.lang).toBe("text");

    const allowed = new Set(blocks.map((b) => `data:${b.mimeType};base64,${b.data}`));
    const peeled = peelEnvelope({ content: [...blocks, { type: "text", text: "ok" }] }, 0, allowed);
    expect(peeled?.texts).toEqual(["ok"]);
    expect(peeled?.images).toEqual([...allowed]);
    expect(peeled?.rest).toEqual([]);
  });

  test("toolResult skips structuredContent repeat check cleanly when no texts exist or texts are non-JSON", () => {
    const payload1 = JSON.stringify({ content: [], structuredContent: { ok: true, count: 42 } });
    const res1 = toolResult(payload1);
    expect(res1.lang).toBe("json");
    expect(JSON.parse(res1.text)).toEqual({ ok: true, count: 42 });

    const payload2 = JSON.stringify({
      content: [{ type: "text", text: "Completed search successfully." }],
      structuredContent: { ok: true, items: [1, 2, 3] },
    });
    const res2 = toolResult(payload2);
    expect(res2.text).toContain("Completed search successfully.");
    expect(res2.text).toContain('"items"');
  });
});

describe("perf-wave71: question/model", () => {
  function refAnswerProblems(question: AgentQuestion, answer: Answer): ReturnType<typeof answerProblems> {
    if (question.state.kind !== "pending") return [{ kind: "notPending" }];
    const problems: ReturnType<typeof answerProblems> = Object.keys(answer.selections)
      .filter((key) => !question.items.some((item) => item.id === key))
      .sort()
      .map((item) => ({ kind: "unknownItem", item }));
    for (const item of question.items) {
      const chosen = answer.selections[item.id] ?? { optionIDs: [], other: "" };
      if (chosen.optionIDs.length === 0 && !(chosen.other ?? "").trim()) {
        problems.push({ kind: "unanswered", item: item.id });
        continue;
      }
      for (const option of chosen.optionIDs) {
        if (!item.options.some((candidate) => candidate.id === option)) {
          problems.push({ kind: "unknownOption", item: item.id, option });
        }
      }
      if (chosen.other && !item.allowsOther) problems.push({ kind: "otherNotAllowed", item: item.id });
      if (!item.multiSelect && chosen.optionIDs.length + (chosen.other ? 1 : 0) > 1) {
        problems.push({ kind: "tooManyChoices", item: item.id });
      }
    }
    return problems;
  }

  test("answerProblems matches O(K*I + C*O) reference across 100 randomized answers", () => {
    const rand = mulberry32(0x71a1);
    for (let trial = 0; trial < 100; trial += 1) {
      const itemCount = 1 + Math.floor(rand() * 10);
      const question: AgentQuestion = {
        id: `ask-${trial}`,
        state: { kind: "pending" },
        source: { session: "s1", permission: "p1", harness: "claude" },
        items: Array.from({ length: itemCount }, (_, i) => ({
          id: `item-${i}`,
          prompt: `Prompt ${i}`,
          options: Array.from({ length: 1 + Math.floor(rand() * 10) }, (_, j) => ({
            id: `o-${j}`,
            label: `Label ${j}`,
          })),
          multiSelect: rand() < 0.5,
          allowsOther: rand() < 0.5,
        })),
      };
      const selections: Answer["selections"] = {};
      const keyCount = Math.floor(rand() * (itemCount + 4));
      for (let k = 0; k < keyCount; k += 1) {
        const key = rand() < 0.8 ? `item-${Math.floor(rand() * itemCount)}` : `ghost-${k}`;
        const optCount = Math.floor(rand() * 5);
        const optionIDs: string[] = [];
        for (let c = 0; c < optCount; c += 1) {
          optionIDs.push(rand() < 0.8 ? `o-${Math.floor(rand() * 10)}` : `bad-${c}`);
        }
        selections[key] = { optionIDs, other: rand() < 0.3 ? "custom" : "" };
      }
      const answer: Answer = { selections };
      expect(answerProblems(question, answer)).toEqual(refAnswerProblems(question, answer));
    }
  });

  test("reply formats labels in item option order and enforces annotation byte bound", () => {
    const question: AgentQuestion = {
      id: "ask-preview",
      state: { kind: "pending" },
      source: { session: "s1", permission: "p1", harness: "claude", answerOption: "allow_once" },
      items: [
        {
          id: "q1",
          prompt: "Pick two",
          options: [
            { id: "a", label: "Alpha" },
            { id: "b", label: "Beta" },
            { id: "c", label: "Gamma" },
          ],
          multiSelect: true,
          allowsOther: true,
        },
        {
          id: "q2",
          prompt: "Preview check",
          options: [
            { id: "small", label: "Small", preview: { text: "short preview", format: "markdown" } },
            { id: "huge", label: "Huge", preview: { text: "🚀".repeat(20_000), format: "markdown" } },
          ],
          multiSelect: false,
          allowsOther: false,
        },
      ],
    };
    const r1 = reply(question, {
      selections: {
        q1: { optionIDs: ["c", "a"], other: "Delta" },
        q2: { optionIDs: ["small"], other: "" },
      },
    });
    expect(r1.answers).toEqual({ "Pick two": "Alpha, Gamma, Delta", "Preview check": "Small" });
    expect(r1.annotations).toEqual({ "Preview check": { preview: "short preview" } });

    const r2 = reply(question, {
      selections: {
        q1: { optionIDs: ["a"], other: "" },
        q2: { optionIDs: ["huge"], other: "" },
      },
    });
    expect(r2.annotations).toBeUndefined();
  });
});

describe("perf-wave71: conversation/laneReport", () => {
  test("laneNotice indexes structured noticeThreads and preserves delivery parsing across many threads", () => {
    const noticeThreads = [
      { id: "from:alpha/pr:10", sender: "alpha-authoritative", preview: "old preview" },
      { id: "from:beta/pr:20", sender: "beta", preview: "beta preview" },
    ];
    const text = [
      "[inbox] 3 new messages",
      "- 1 new in chat from alpha, helper (thread from:alpha/pr:10)",
      "  > helper: first line",
      "  > second line",
      "- 1 new in chat from gamma (thread from:gamma/pr:30)",
      "  > gamma: quoted hello",
    ].join("\n");
    const payload: LaneNoticePayload = { name: "inbox", text, raw: text, noticeThreads };
    const parsed = laneNotice(payload);
    expect(parsed?.kind).toBe("inbox");
    expect(parsed?.threads?.map((t) => ({ id: t.id, sender: t.sender, preview: t.preview }))).toEqual([
      { id: "from:alpha/pr:10", sender: "alpha-authoritative", preview: "first line\nsecond line" },
      { id: "from:beta/pr:20", sender: "beta", preview: "beta preview" },
      { id: "from:gamma/pr:30", sender: "gamma", preview: "quoted hello" },
    ]);
  });
});

describe("perf-wave71: conversation/sentVideos", () => {
  test("sentVideosOf and withoutRepeatedVideos match framed notes, posters, and duplicate parts in O(N+M)", () => {
    const row = {
      id: "r1",
      kind: "user",
      text: "Frames from the video demo.mov (0:08, 1920×1080), in order, at: 0:00, 0:04",
      images: [{ name: "demo.mov frame at 0:00", mimeType: "image/jpeg", src: "data:image/jpeg;base64,AA" }],
      inlineParts: [
        {
          kind: "file",
          name: "demo.mov",
          mimeType: "video/mp4",
          uri: "file:///tmp/demo.mov",
          size: 1024,
          width: 1920,
          height: 1080,
        },
        {
          kind: "file",
          name: "demo.mov",
          mimeType: "video/mp4",
          uri: "file:///tmp/copy/demo.mov",
          size: 1024,
        },
        {
          kind: "file",
          name: "other.mp4",
          mimeType: "video/mp4",
          uri: "file:///tmp/other.mp4",
          size: 2048,
          width: 640,
          height: 480,
        },
      ],
    } as unknown as AcpmuxRow;
    const videos = sentVideosOf(row);
    expect(videos.map((v) => ({ name: v.name, path: v.path, poster: v.poster?.src }))).toEqual([
      { name: "demo.mov", path: "/tmp/demo.mov", poster: "data:image/jpeg;base64,AA" },
      { name: "demo.mov", path: "/tmp/copy/demo.mov", poster: "data:image/jpeg;base64,AA" },
      { name: "other.mp4", path: "/tmp/other.mp4", poster: undefined },
    ]);
    const deduped = withoutRepeatedVideos(row.inlineParts as PromptContentPart[], videos);
    expect(deduped.length).toBe(2);
  });
});

describe("perf-wave71: session-info/changesStatus", () => {
  test("changesStatus aggregates failing checks and multi-kind line breakdowns accurately", () => {
    const answer = {
      readFrom: 1700000000,
      pullRequest: {
        title: "Perf wave",
        state: "open",
        additions: 30,
        deletions: 10,
        comments: 2,
        checks: { state: "failed", failingOnBase: 1 },
        checkList: [
          { name: "lint", state: "passed" },
          { name: "unit", state: "failed" },
          { name: "e2e", state: "failed" },
        ],
        files: [
          { path: "src/app.ts", additions: 20, deletions: 5 },
          { path: "src/app.test.ts", additions: 10, deletions: 5 },
        ],
      },
    } as unknown as PullRequestAnswer;
    const status = changesStatus(answer);
    expect(status?.failing).toBe(2);
    expect(status?.failingOnBase).toBe(1);
    expect(status?.breakdown).toEqual({
      code: { additions: 20, deletions: 5 },
      tests: { additions: 10, deletions: 5 },
    });
  });
});

describe("perf-wave71: conversation/agentMessages", () => {
  test("agentMessage parses heredocs without dynamic RegExp and messageDelivery handles recipient-name stripping", () => {
    const cmd = "tell-coordinator --to reviewer <<'EOF'\nline 1\n  EOF  ";
    const parsed = agentMessage({
      id: "t1",
      kind: "execute",
      title: "bash",
      status: "completed",
      command: cmd,
    });
    expect(parsed?.channel).toBe("coordinator");
    expect(parsed?.to).toBe("reviewer");
    expect(parsed?.text).toBe("line 1");

    expect(
      messageDelivery(
        { status: "completed", output: "Sent to undelivered successfully" },
        { channel: "coordinator", to: "undelivered", text: "hello" },
      ),
    ).toBe("sent");
    expect(
      messageDelivery(
        { status: "completed", output: "Message was not delivered to reviewer" },
        { channel: "coordinator", to: "reviewer", text: "hello" },
      ),
    ).toBe("failed");

    // CRLF heredoc delimiter handling: standalone parses body; trailing command disqualifies card.
    const crlfSolo = agentMessage({
      id: "t2",
      kind: "execute",
      title: "bash",
      status: "completed",
      command: "tell-coordinator --to reviewer <<'EOF'\r\nhello\r\nEOF\r\n",
    });
    expect(crlfSolo?.channel).toBe("coordinator");
    expect(crlfSolo?.to).toBe("reviewer");
    expect(crlfSolo?.text).toBe("hello");

    const crlfCompound = agentMessage({
      id: "t3",
      kind: "execute",
      title: "bash",
      status: "completed",
      command: "tell-coordinator --to reviewer <<'EOF'\r\nhello\r\nEOF\r\ngit push\r\n",
    });
    expect(crlfCompound).toBeUndefined();

    // Non-ASCII recipient names bypass ASCII-only lowercase substring guard and avoid cache key collision.
    expect(
      messageDelivery(
        { status: "completed", output: "Sent to \u0130 successfully" },
        { channel: "coordinator", to: "\u0130", text: "hi" },
      ),
    ).toBe("sent");
    expect(
      messageDelivery(
        { status: "completed", output: "Sent to i\u0307 successfully" },
        { channel: "coordinator", to: "i\u0307", text: "hi" },
      ),
    ).toBe("sent");
  });
});
