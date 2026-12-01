import { describe, expect, test } from "bun:test";
import type { AcpmuxRow } from "../../../chat/transcript/model";
import { TurnEndWatch } from "./turnEndClose";
import { WORKED } from "../../../chat/transcript/conversation/turns";

const user = (id: string) => ({ id, version: 1, at: 1, kind: "user", text: "Run the build" }) as AcpmuxRow;
const rows = [user("first"), user("second")];

describe("TurnEndWatch", () => {
  test("a turn's end closes its last turn, once, and a re-read agrees", () => {
    const watch = new TurnEndWatch();
    expect(watch.see("chat", false, rows)).toBeUndefined();
    expect(watch.see("chat", true, rows)).toBeUndefined();
    const closed = watch.see("chat", false, rows);
    expect(closed).toEqual({ session: "chat", keys: [`${WORKED}-second`], rows });
    // The same render read again, and the renders after, give the same object: its effect runs once.
    expect(watch.see("chat", false, rows)).toBe(closed!);
    expect(watch.see("chat", true, rows)).toBe(closed!);
  });

  test("a chat switch is no turn's end", () => {
    const watch = new TurnEndWatch();
    expect(watch.see("one", true, rows)).toBeUndefined();
    expect(watch.see("two", false, rows)).toBeUndefined();
  });

  test("a turn that ends with no prompt closes nothing new", () => {
    const watch = new TurnEndWatch();
    watch.see("chat", true, rows);
    const closed = watch.see("chat", false, rows);
    watch.see("chat", true, []);
    expect(watch.see("chat", false, [])).toBe(closed!);
  });

  test("an ended turn's open fold closes once, in the render that saw the end", () => {
    const watch = new TurnEndWatch();
    watch.see("chat", true, rows);
    const closed = watch.see("chat", false, rows);
    const open = new Set([`${WORKED}-second`, "other"]);
    expect(watch.foldsWithout(closed, open)).toEqual(new Set(["other"]));
    // The reader opens it again: it stays open.
    expect(watch.foldsWithout(closed, open)).toBeUndefined();
    expect(watch.foldsWithout(undefined, open)).toBeUndefined();
  });

  test("an ended turn with nothing open sets nothing", () => {
    const watch = new TurnEndWatch();
    watch.see("chat", true, rows);
    expect(watch.foldsWithout(watch.see("chat", false, rows), new Set(["other"]))).toBeUndefined();
  });
});
