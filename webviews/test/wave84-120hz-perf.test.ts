import { describe, expect, test } from "bun:test";
import {
  INLINE_ATTACHMENT_MARK,
  inlineTokenIds,
  linkItems,
  orderedByMarks,
} from "../src/agent-session/acpmux/attachments";
import { WriteKeys, commitParams, pushParams } from "../src/agent-session/acpmux/changes/gitWrite";
import { draftsFrom } from "../src/agent-session/acpmux/composer/draftStash";
import { attachedImages } from "../src/agent-session/acpmux/direct/queue";
import { recordedPromptParts } from "../src/agent-session/acpmux/inlinePrompt";
import { processesOf } from "../src/agent-session/acpmux/session-info/processes";

describe("Wave 84 — attachments single-pass token/order/link fast paths", () => {
  test("inlineTokenIds extracts token ids in order without flatMap", () => {
    const text = `hello ${INLINE_ATTACHMENT_MARK}a1${INLINE_ATTACHMENT_MARK} and ${INLINE_ATTACHMENT_MARK}b2${INLINE_ATTACHMENT_MARK}`;
    expect(inlineTokenIds(text, (id) => id === "a1" || id === "b2")).toEqual(["a1", "b2"]);
    expect(inlineTokenIds("plain text")).toEqual([]);
  });

  test("orderedByMarks preserves reference when already sorted and reorders only when out of order", () => {
    const items = [{ id: "a" }, { id: "x" }, { id: "b" }];
    expect(orderedByMarks(items, ["a", "b"])).toBe(items);
    const reordered = orderedByMarks(items, ["b", "a"]);
    expect(reordered).not.toBe(items);
    expect(reordered.map((x) => x.id)).toEqual(["b", "x", "a"]);
  });

  test("linkItems filters absolute paths and normalizes folder boolean", () => {
    expect(
      linkItems({
        items: [
          { path: "/tmp/a.ts", folder: false },
          { path: "relative/b.ts", folder: true },
          { path: "/tmp/dir", folder: true },
          null,
        ],
      }),
    ).toEqual([
      { path: "/tmp/a.ts", folder: false },
      { path: "/tmp/dir", folder: true },
    ]);
  });
});

describe("Wave 84 — WriteKeys zero-JSON primitive fingerprinting", () => {
  test("produces stable keys independent of property insertion order and distinguishes values", () => {
    let seq = 0;
    const keys = new WriteKeys(() => `k-${++seq}`);
    const k1 = keys.keyFor("commit", commitParams("msg", "all", "abc123", true, "s1"));
    const k2 = keys.keyFor("commit", {
      expected_head: "abc123",
      include_untracked: true,
      all: true,
      message: "msg",
      session_id: "s1",
    });
    expect(k2).toBe(k1);
    const k3 = keys.keyFor("commit", commitParams("msg2", "all", "abc123", true, "s1"));
    expect(k3).not.toBe(k1);
    const p1 = keys.keyFor("push", pushParams("abc123", "s1"));
    expect(keys.keyFor("push", { expected_head: "abc123", session_id: "s1" })).toBe(p1);
  });
});

describe("Wave 84 — single-pass draftsFrom, attachedImages, recordedPromptParts, processesOf", () => {
  test("handles malformed entries cleanly", () => {
    expect(draftsFrom({ drafts: [null, { id: "d1", text: "hi", at: 100, attachments: [] }] })).toHaveLength(1);
    expect(attachedImages([])).toEqual([]);
    expect(recordedPromptParts({ inlineParts: [{ kind: "text", text: "hello" }] })).toEqual([
      { kind: "text", text: "hello" },
    ]);
    expect(processesOf({ processes: [null] }, "s1")).toEqual([]);
  });
});
