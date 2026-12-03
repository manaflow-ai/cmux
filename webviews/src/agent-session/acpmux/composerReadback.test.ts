import { describe, expect, it } from "vitest";
import { ComposerReadback, type ComposerReadbackEnv } from "./composerReadback";

function rig() {
  let now = 0;
  const frames: (() => void)[] = [];
  const state = { bubble: false, chips: 0, send: false };
  const env: ComposerReadbackEnv = {
    now: () => now,
    frame: (run) => void frames.push(run),
    afterPaint: (run) => run(),
    bubbleDrawn: () => state.bubble,
    chipCount: () => state.chips,
    sendEnabled: () => state.send,
  };
  const sent: Record<string, unknown>[] = [];
  const readback = new ComposerReadback(env);
  readback.connect(async (_method, params) => void sent.push(params));
  const tick = (ms: number) => {
    now += ms;
    frames.splice(0).forEach((run) => run());
  };
  return { readback, state, sent, tick, at: (ms: number) => void (now = ms) };
}

describe("composer readback marks", () => {
  it("times a send from its Enter to the frame that draws the bubble", () => {
    const { readback, state, sent, tick, at } = rig();
    at(100);
    readback.enter(100);
    at(130);
    readback.sendBegan("p1");
    readback.sendShown("p1");
    tick(10);
    state.bubble = true;
    tick(6);
    expect(sent).toEqual([{ kind: "send", ms: 46, drawn: true }]);
  });

  it("counts a prompt once even when the ahead draw and the send both call", () => {
    const { readback, state, sent, tick } = rig();
    readback.sendBegan("p1");
    readback.sendBegan("p1");
    state.bubble = true;
    readback.sendShown("p1");
    readback.sendShown("p1");
    tick(5);
    expect(sent).toHaveLength(1);
  });

  it("times a drop to its chip and says whether Send was enabled, with no names", () => {
    const { readback, state, sent, tick, at } = rig();
    at(10);
    readback.attached(10, 2, 4096, "drop", 0);
    tick(8);
    state.chips = 2;
    state.send = true;
    tick(8);
    expect(sent).toEqual([
      { kind: "attach", ms: 16, drawn: true, count: 2, bytes: 4096, via: "drop", sendEnabled: true },
    ]);
  });

  it("reports an undrawn chip after the wait, send disabled", () => {
    const { readback, sent, tick } = rig();
    readback.attached(0, 1, 10, undefined, 0);
    tick(6_000);
    expect(sent[0]).toMatchObject({ kind: "attach", drawn: false, sendEnabled: false, via: "other" });
  });
});
