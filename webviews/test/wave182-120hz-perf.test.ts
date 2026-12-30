import { describe, expect, test } from "bun:test";
import { OrderedRows } from "../src/agent-session/acpmux/direct/orderedRows";
import { coldArchive } from "../src/agent-session/acpmux/sessionList";
import { conversation } from "../src/pages/home-channels/daemonHome";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

const mkRow = (id: string, at: number, text = id): AcpmuxRow =>
  ({ id, kind: "assistant", text, at, version: 1 }) as unknown as AcpmuxRow;

describe("Wave 182 120Hz perf regressions", () => {
  test("OrderedRows reuses orderedIndex on full sort and skips work in placeLocalLast when local is empty", () => {
    const rows = new OrderedRows();
    rows.current = 10;
    rows.set("r2", mkRow("r2", 1700000200));
    rows.current = 5;
    rows.set("r1", mkRow("r1", 1700000100));
    rows.current = undefined;
    rows.placeLocalLast();
    const ordered = rows.inOrder();
    expect(ordered.map((r) => r.id)).toEqual(["r1", "r2"]);
    rows.current = 7;
    rows.set("r15", mkRow("r15", 1700000150));
    expect(rows.inOrder().map((r) => r.id)).toEqual(["r1", "r15", "r2"]);
  });

  test("coldArchive filters empty message bodies without flatMap singleton arrays", () => {
    const parsed = coldArchive({
      archivedAt: 1000,
      messages: 3,
      bytesBefore: 500,
      bytesAfter: 120,
      last: [
        { role: "user", text: "hello", at: 1700000010 },
        { role: "assistant", text: "", at: 1700000020 },
        null,
        { text: "world", at: 1700000030 },
      ],
    });
    expect(parsed).toEqual({
      archivedAt: 1000,
      messages: 3,
      bytesBefore: 500,
      bytesAfter: 120,
      last: [
        { role: "user", text: "hello", at: 1700000010 },
        { role: "assistant", text: "world", at: 1700000030 },
      ],
    });
    expect(coldArchive(null)).toBeUndefined();
  });

  test("daemonHome conversation previews text without scanning attachments, and falls back to attachment names", () => {
    const withText = conversation(
      {
        id: "c1",
        owner: "local",
        title: "Chat",
        participants: [{ id: "me" }, { id: "chief", chief: true }],
        last_seq: 2,
        last_message: {
          seq: 2,
          author: "chief",
          parts: [
            { type: "text", text: "hello" },
            { type: "attachment", name: "a.png" },
            { type: "text", text: "world" },
          ],
        },
      },
      "me",
    );
    expect(withText.lastText).toBe("hello  world");

    const filesOnly = conversation(
      {
        id: "c2",
        owner: "local",
        title: "Files",
        participants: [{ id: "me" }, { id: "chief", chief: true }],
        last_seq: 1,
        last_message: {
          seq: 1,
          author: "chief",
          parts: [
            { type: "attachment", name: "one.png" },
            { type: "attachment", name: "two.pdf" },
          ],
        },
      },
      "me",
    );
    expect(filesOnly.lastText).toBe("one.png, two.pdf");
  });
});
