import { describe, expect, it } from "bun:test";
import { startOnForkOrFallback } from "./forkFallback";

const LINE = "starting a fresh machine: no warm copy of this project yet";
const cloud = { at: "there", place: "cloud" };
const forkReply = {
  placement: cloud,
  fork: { at: "fork", machine: "vm_a", clientKey: "autocloud-s1" },
  fallback: { placement: cloud, forkTimeoutMs: 50, line: LINE },
};

describe("startOnForkOrFallback", () => {
  it("starts on the copy when the fork answers", async () => {
    expect(await startOnForkOrFallback(forkReply, async () => "vm_b")).toEqual({ on: "fork", machine: "vm_b" });
  });
  it("falls back with the cold line when the fork rejects", async () => {
    const s = await startOnForkOrFallback(forkReply, async () => {
      throw new Error("403 agent key");
    });
    expect(s).toMatchObject({ on: "placement", placement: cloud, line: LINE });
    expect(s.on === "placement" && s.why).toContain("403 agent key");
  });
  it("falls back when the fork answers nothing (refused)", async () => {
    expect(await startOnForkOrFallback(forkReply, async () => undefined)).toMatchObject({
      on: "placement",
      line: LINE,
    });
  });
  it("falls back when the fork outlasts its bound", async () => {
    const s = await startOnForkOrFallback(forkReply, () => new Promise(() => {}));
    expect(s.on === "placement" && s.why).toContain("took over");
  });
  it("keeps the warm placement with no line when the daemon says warm", async () => {
    const reply = {
      placement: { at: "here" },
      fork: { at: "warm", why: "no Cloud parent" },
      fallback: { placement: { at: "here" }, forkTimeoutMs: 1 },
    };
    let called = false;
    const s = await startOnForkOrFallback(reply, async () => {
      called = true;
      return "x";
    });
    expect(called).toBe(false);
    expect(s).toEqual({ on: "placement", placement: { at: "here" }, why: "no Cloud parent" });
  });
  it("is the old placement when autoCloud is off (no fork field)", async () => {
    expect(await startOnForkOrFallback({ placement: { at: "here" } }, async () => "x")).toEqual({
      on: "placement",
      placement: { at: "here" },
    });
  });
});
