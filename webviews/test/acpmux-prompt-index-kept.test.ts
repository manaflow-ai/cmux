// l10n-allow-file: fixture IDs and comments are not shipped UI.
// A switch back to a chat takes its prompt index from the read it had when it was last open
// (direct.ts `promptIndexKept`), instead of reading and parsing the whole index again: a 1M-row
// chat's index was 72.6 MB of replies on every switch back (bench/chat-felt-open.bench.ts; Leo,
// 2026-11-29: "ya ok i'd like us to aim for smooth 120hz tbh").
import { expect, test } from "bun:test";
import { PromptHeads } from "../src/agent-session/acpmux/promptHeads";
import { directClientStub } from "./support/directClientStub";

type Client = {
  readPromptIndex(sessionId: string, before: number, tries?: number): Promise<boolean>;
  keepPromptIndex(): void;
  promptIndex?: { heads?: PromptHeads };
  promptIndexKept: Map<string, unknown>;
  selectionGeneration: number;
  rowsGeneration?: number;
};

const prompt = (seq: number) => ({
  sessionId: "a",
  seq,
  at: seq,
  dir: "mux",
  kind: "user_message",
  msg: { text: `Question ${seq}` },
});

function client() {
  const asked: number[] = [];
  const stub = directClientStub<Client>({
    promptIndexKept: new Map(),
    emit: () => undefined,
    typed: async (_method: string, params: { beforeSeq: number }) => {
      asked.push(params.beforeSeq);
      const events = [1, 5, 9, 13].filter((seq) => seq < params.beforeSeq).map(prompt);
      return { events, hasMore: false };
    },
  });
  return { stub, asked };
}

const seqs = (heads?: PromptHeads) => Array.from(heads?.seqs.subarray(0, heads.length) ?? []);

test("a switch back reads no prompt index: the one kept names the same prompts", async () => {
  const { stub, asked } = client();
  expect(await stub.readPromptIndex("a", 14)).toBe(true);
  expect(asked).toEqual([14]);
  const read = seqs(stub.promptIndex?.heads);
  // Switched away, then back with the same held records.
  stub.keepPromptIndex();
  stub.selectionGeneration += 1;
  stub.promptIndex = undefined;
  expect(await stub.readPromptIndex("a", 14)).toBe(true);
  expect(asked).toEqual([14]);
  expect(seqs(stub.promptIndex?.heads)).toEqual(read);
  // Back with more held (an older page loaded): the kept index cut to the prompts before them.
  stub.keepPromptIndex();
  stub.promptIndex = undefined;
  expect(await stub.readPromptIndex("a", 9)).toBe(true);
  expect(asked).toEqual([14]);
  expect(seqs(stub.promptIndex?.heads)).toEqual([1, 5]);
});

test("a switch back reads the index again when the held records start past what it named", async () => {
  const { stub, asked } = client();
  await stub.readPromptIndex("a", 10);
  stub.keepPromptIndex();
  stub.promptIndex = undefined;
  // The chat grew: its held records now start after the kept index's cursor.
  expect(await stub.readPromptIndex("a", 14)).toBe(true);
  expect(asked).toEqual([10, 14]);
  expect(seqs(stub.promptIndex?.heads)).toEqual([1, 5, 9, 13]);
});

test("a kept index of other rows (another generation of the chat) is read again", async () => {
  const { stub, asked } = client();
  stub.rowsGeneration = 1;
  await stub.readPromptIndex("a", 14);
  stub.keepPromptIndex();
  stub.promptIndex = undefined;
  stub.rowsGeneration = 2;
  await stub.readPromptIndex("a", 14);
  expect(asked).toEqual([14, 14]);
  expect(stub.promptIndexKept.has("a")).toBe(false);
});
