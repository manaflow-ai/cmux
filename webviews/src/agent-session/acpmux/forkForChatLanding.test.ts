import { describe, expect, test } from "bun:test";
import { decideAuto, landingOfReply, landingTextKey } from "./autoWhereModel";

const cloud = { placement: { at: "there", place: "cloud" }, reason: { code: "over_budget" }, why: "busy" };
const fork = { at: "fork", machine: "m-parent", clientKey: "k1" };
const fallback = { placement: { at: "there", place: "cloud" }, forkTimeoutMs: 50 };

describe("RFD 0168 2b: Auto starts a Cloud chat's new chat on a fork", () => {
  test("fork: the chat starts on the copy", async () => {
    const calls: [string, string][] = [];
    const landing = await landingOfReply({ ...cloud, fork, fallback }, async (m, k) => {
      calls.push([m, k]);
      return "m-copy";
    });
    expect(calls).toEqual([["m-parent", "k1"]]);
    expect(landing).toMatchObject({ went: "cloud", machine: "m-copy" });
    expect(landingTextKey(landing)).toBe("auto.wentFork");
  });

  test("refused fork: falls back to the warm placement, no machine", async () => {
    const landing = await landingOfReply({ ...cloud, fork, fallback }, async () => undefined);
    expect(landing.went).toBe("cloud");
    expect(landing.machine).toBeUndefined();
    expect(landing.line).toBeUndefined();
    expect(landing.why).toContain("refused");
  });

  test("failed fork onto a fresh machine shows the daemon's one line", async () => {
    const line = "starting a fresh machine: no warm copy of this project yet";
    const landing = await landingOfReply({ ...cloud, fork, fallback: { ...fallback, line } }, async () => {
      throw new Error("boom");
    });
    expect(landing).toMatchObject({ went: "cloud", line });
    expect(landing.machine).toBeUndefined();
  });

  test("fork timeout falls back", async () => {
    const landing = await landingOfReply({ ...cloud, fork, fallback }, () => new Promise(() => {}));
    expect(landing.machine).toBeUndefined();
    expect(landing.why).toContain("took over");
  });

  test("fallback placement here runs here", async () => {
    const landing = await landingOfReply(
      { ...cloud, fork, fallback: { placement: { at: "here" }, forkTimeoutMs: 50 } },
      async () => undefined,
    );
    expect(landing.went).toBe("here");
  });

  test("AutoCloud off (no fork call): a fork reply is the plain decision", async () => {
    let asked = false;
    const landing = await decideAuto(async () => ({ ...cloud, fork, fallback }), [], undefined);
    expect(landing).toEqual({ went: "cloud", code: "over_budget", why: "busy" });
    const landing2 = await decideAuto(
      async () => cloud,
      [],
      async () => {
        asked = true;
        return "x";
      },
    );
    expect(asked).toBe(false);
    expect(landing2.machine).toBeUndefined();
  });
});
