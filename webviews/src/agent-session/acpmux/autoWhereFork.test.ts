import { describe, expect, it } from "bun:test";
import { decideAuto, landingOnFork } from "./autoWhereModel";

const cloud = { at: "there", place: "cloud" };
const here = { at: "here" };
const forkReply = {
  placement: cloud,
  reason: { code: "fork" },
  fork: { at: "fork", machine: "m-parent", clientKey: "k1" },
  fallback: { placement: here, forkTimeoutMs: 50, line: "starting here" },
};

describe("landingOnFork (RFD 0168 2b p2)", () => {
  it("starts on the App's copy of the parent", async () => {
    const asked: string[] = [];
    const landing = await landingOnFork(forkReply, async (machine, key) => {
      asked.push(`${machine}/${key}`);
      return "m-copy";
    });
    expect(asked).toEqual(["m-parent/k1"]);
    expect(landing).toEqual({ went: "cloud", code: "fork", machine: "m-copy" });
  });

  it("a refused fork lands on the daemon's fallback, saying why", async () => {
    const landing = await landingOnFork(forkReply, async () => undefined);
    expect(landing.went).toBe("here");
    expect(landing.machine).toBeUndefined();
    expect(landing.why).toContain("m-parent");
  });

  it("a slow fork falls back at its bound", async () => {
    const landing = await landingOnFork(forkReply, () => new Promise(() => {}));
    expect(landing.went).toBe("here");
    expect(landing.why).toContain("took over");
  });

  it("decideAuto without a fork ask never forks", async () => {
    let forked = false;
    const landing = await decideAuto(
      async () => forkReply,
      [],
      undefined,
      async () => {
        forked = true;
        return "m-copy";
      },
    );
    expect(forked).toBe(false);
    expect(landing).toEqual({ went: "cloud", code: "fork" });
  });

  it("decideAuto with a fork ask starts on the copy", async () => {
    const landing = await decideAuto(
      async () => forkReply,
      [],
      { parent: { machine: "m-parent", fork: true }, key: "k1" },
      async () => "m-copy",
    );
    expect(landing.machine).toBe("m-copy");
  });
});
