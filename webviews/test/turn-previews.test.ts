// l10n-allow-file: fixture transcript text, never shipped UI.
// RFD 0199 step 4(b): the rail card's reply preview for a turn the prompt index carried no reply head for. One
// bounded page per turn, reads in flight for one seq are one read, an LRU of 256 per chat, and a failed turn backs
// off alone. Read counts, not wall times, so a loaded runner cannot flake them.
import { expect, test } from "bun:test";
import {
  TURN_PREVIEWS,
  TURN_PREVIEW_CHARS,
  TURN_PREVIEW_RETRY_MS,
  TurnPreviews,
  replyFromPage,
  turnPreviewParams,
} from "../src/agent-session/acpmux/direct/turnPreviews";
import type { EventRecord } from "../src/agent-session/acpmux/direct/records";

const chunk = (seq: number, text: string, messageId = "m1"): EventRecord => ({
  seq,
  at: seq,
  dir: "in",
  kind: "agent_message_chunk",
  msg: {
    method: "session/update",
    params: { update: { sessionUpdate: "agent_message_chunk", messageId, content: { type: "text", text } } },
  },
});
const prompt = (seq: number): EventRecord => ({ seq, at: seq, dir: "mux", kind: "user_message", msg: { text: "q" } });

test("replyFromPage joins the first message's chunks and stops at the next turn or person steer", () => {
  const page = [chunk(11, "Hello "), chunk(12, "world."), chunk(13, "other", "m2"), prompt(14), chunk(15, "next")];
  expect(replyFromPage(page, 10)).toBe("Hello world.");
  expect(replyFromPage([prompt(11), chunk(12, "later")], 10)).toBe("");
  expect(replyFromPage([chunk(11, "x".repeat(5_000))], 10).length).toBe(TURN_PREVIEW_CHARS);
  const personSteer: EventRecord = {
    seq: 11,
    at: 11,
    dir: "mux",
    kind: "user_message",
    msg: { text: "here is another screen as well", steer: true, promptId: "p-steer" },
  };
  const imageOnlySteer: EventRecord = {
    seq: 11,
    at: 11,
    dir: "mux",
    kind: "user_message",
    msg: { text: "", steer: true, promptId: "p-img", images: [{ id: "img-1", mimeType: "image/png" }] },
  };
  const inboxProvenanceSteer: EventRecord = {
    seq: 11,
    at: 11,
    dir: "mux",
    kind: "user_message",
    msg: {
      text: "[inbox] New messages from other agents",
      steer: true,
      _meta: { provenance: { kind: "inbox_notice", to: "c" } },
    },
  };
  const autoResumeSteer: EventRecord = {
    seq: 11,
    at: 11,
    dir: "mux",
    kind: "user_message",
    msg: {
      text: "continue from where you left off",
      steer: true,
      _meta: { provenance: { kind: "auto_resume", attempt: 1 } },
    },
  };
  const chiefSteer: EventRecord = {
    seq: 11,
    at: 11,
    dir: "mux",
    kind: "user_message",
    msg: { text: "chief steer", steer: true, promptId: "optchat-chief:1" },
  };
  const blankSteer: EventRecord = {
    seq: 11,
    at: 11,
    dir: "mux",
    kind: "user_message",
    msg: { text: "   ", steer: true, promptId: "p-blank" },
  };
  const crossSessionSteer: EventRecord = {
    seq: 11,
    at: 11,
    dir: "mux",
    kind: "user_message",
    msg: {
      text: '<cross-session-message from="s2" from-name="coord">hello from coord</cross-session-message>',
      steer: true,
      promptId: "p-xsession",
    },
  };
  const withdrawnSteer: EventRecord = {
    seq: 11,
    at: 11,
    dir: "mux",
    kind: "user_message",
    msg: { text: "oops nevermind", steer: true, promptId: "p-withdrawn" },
  };
  const withdrawEvent: EventRecord = {
    seq: 12,
    at: 12,
    dir: "mux",
    kind: "steer_withdrawn",
    msg: { promptId: "p-withdrawn" },
  };
  expect(replyFromPage([personSteer, chunk(12, "Checking the Import shot.")], 10)).toBe("");
  expect(replyFromPage([personSteer, chunk(12, "Checking the Import shot.")], 11)).toBe("Checking the Import shot.");
  expect(replyFromPage([imageOnlySteer, chunk(12, "Saw your screenshot.")], 10)).toBe("");
  expect(replyFromPage([inboxProvenanceSteer, chunk(12, "Still replying.")], 10)).toBe("Still replying.");
  expect(replyFromPage([autoResumeSteer, chunk(12, "Still replying.")], 10)).toBe("Still replying.");
  expect(replyFromPage([chiefSteer, chunk(12, "Still replying.")], 10)).toBe("Still replying.");
  expect(replyFromPage([blankSteer, chunk(12, "Still replying.")], 10)).toBe("Still replying.");
  expect(replyFromPage([crossSessionSteer, chunk(12, "Still replying.")], 10)).toBe("Still replying.");
  expect(replyFromPage([withdrawnSteer, withdrawEvent, chunk(13, "Still replying.")], 10)).toBe("Still replying.");
});

test("the page read is bounded", () => {
  const params = turnPreviewParams("s", 42);
  expect(params.afterSeq).toBe(42);
  expect(params.limit).toBeLessThanOrEqual(64);
  expect(params.maxBytes).toBeLessThanOrEqual(16 * 1024);
});

test("the 257th preview evicts the least recently used", async () => {
  const previews = new TurnPreviews(async (seq) => `reply ${seq}`);
  for (let seq = 0; seq < TURN_PREVIEWS; seq += 1) await previews.load(seq);
  expect(previews.get(0)).toBe("reply 0"); // 0 is now the newest; 1 the oldest
  await previews.load(TURN_PREVIEWS);
  expect(previews.size).toBe(TURN_PREVIEWS);
  expect(previews.get(1)).toBeUndefined();
  expect(previews.get(0)).toBe("reply 0");
});

test("concurrent loads of one seq make one read", async () => {
  let reads = 0;
  let release: () => void = () => {};
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  const previews = new TurnPreviews(async (seq) => {
    reads += 1;
    await gate; // held open until every load below has joined the one read in flight
    return `reply ${seq}`;
  });
  const pending = Array.from({ length: 20 }, () => previews.load(7));
  release();
  const all = await Promise.all(pending);
  expect(new Set(all)).toEqual(new Set(["reply 7"]));
  expect(reads).toBe(1);
  await previews.load(7);
  expect(reads).toBe(1);
});

test("a failed seq backs off alone, and reads again past its back-off", async () => {
  let now = 1_000;
  const asked: number[] = [];
  const previews = new TurnPreviews(
    async (seq) => {
      asked.push(seq);
      if (seq === 1) throw new Error("page failed");
      return `reply ${seq}`;
    },
    TURN_PREVIEWS,
    () => now,
  );
  expect(await previews.load(1)).toBeUndefined();
  expect(await previews.load(1)).toBeUndefined(); // backing off: no read
  expect(await previews.load(2)).toBe("reply 2"); // another turn reads on
  expect(asked).toEqual([1, 2]);
  now += TURN_PREVIEW_RETRY_MS;
  await previews.load(1);
  expect(asked).toEqual([1, 2, 1]);
  // The second failure waits twice as long.
  now += TURN_PREVIEW_RETRY_MS;
  await previews.load(1);
  expect(asked).toEqual([1, 2, 1]);
});

test("a 10k-turn hover sweep keeps 256 previews and reads each turn once", async () => {
  let reads = 0;
  const previews = new TurnPreviews(async (seq) => {
    reads += 1;
    return `reply ${seq}`;
  });
  for (let seq = 0; seq < 10_000; seq += 1) await previews.load(seq);
  expect(previews.size).toBe(TURN_PREVIEWS);
  expect(reads).toBe(10_000);
  // Hovering back over the last 256 reads nothing.
  for (let seq = 10_000 - TURN_PREVIEWS; seq < 10_000; seq += 1) await previews.load(seq);
  expect(reads).toBe(10_000);
});
