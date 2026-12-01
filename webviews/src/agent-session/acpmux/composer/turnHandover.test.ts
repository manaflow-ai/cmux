import { describe, expect, test } from "bun:test";
import { TurnHandover } from "./turnHandover";

describe("TurnHandover", () => {
  test("a running turn that ends with a prompt to run hands over", () => {
    const watch = new TurnHandover(true);
    expect(watch.see(true, true)).toBe(false);
    expect(watch.see(false, true)).toBe(true);
    // The same render read again agrees.
    expect(watch.see(false, true)).toBe(true);
    // The next turn starts.
    expect(watch.see(true, true)).toBe(false);
  });

  test("a chat at rest never hands over", () => {
    const watch = new TurnHandover(false);
    expect(watch.see(false, true)).toBe(false);
  });

  test("a turn that ends with nothing to run does not hand over, and a prompt queued after does not start one", () => {
    const watch = new TurnHandover(true);
    expect(watch.see(false, false)).toBe(false);
    expect(watch.see(false, true)).toBe(false);
  });

  test("a queue emptied or held mid-handover ends it for good", () => {
    const watch = new TurnHandover(true);
    expect(watch.see(false, true)).toBe(true);
    expect(watch.see(false, false)).toBe(false);
    expect(watch.see(false, true)).toBe(false);
  });

  test("the bound ends it", () => {
    const watch = new TurnHandover(true);
    expect(watch.see(false, true)).toBe(true);
    watch.expire();
    expect(watch.see(false, true)).toBe(false);
  });
});
