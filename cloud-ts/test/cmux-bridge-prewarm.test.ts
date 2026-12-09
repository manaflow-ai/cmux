import { expect, test } from "bun:test";
import { CloudError } from "@cloud-ts/client";
import { CLOUD_OPS } from "../apps/cmux-bridge/src/cli-cloud.ts";
import { PREWARM_EVERY_MS, PREWARM_OFF_MS, Prewarmer, prewarmTarget } from "../apps/cmux-bridge/src/prewarm.ts";

type Call = { method: string; path: string; body?: unknown };

function plane(opts: { prewarm?: boolean | "missing"; answer?: () => unknown } = {}) {
  const calls: Call[] = [];
  let now = 10_000;
  const client = {
    async call<T>(method: string, path: string, body?: unknown): Promise<T> {
      calls.push({ method, path, body });
      if (path === "/v1/capabilities") {
        if (opts.prewarm === "missing") throw new CloudError(404, "no such route", true);
        return { features: { prewarm: opts.prewarm ?? true } } as T;
      }
      return (opts.answer ? opts.answer() : { state: "made", machineId: "m_1" }) as T;
    },
  };
  const lines: string[] = [];
  return { calls, lines, warmer: new Prewarmer(client, (l) => lines.push(l), () => now), advance: (ms: number) => (now += ms), posts: () => calls.filter((c) => c.path === "/v1/prewarm") };
}

test("a value names a size and an agent, and nothing else gets through", () => {
  expect(prewarmTarget("md:claude")).toEqual({ size: "md", agent: "claude" });
  expect(prewarmTarget(":")).toEqual({});
  expect(prewarmTarget("huge:codex")).toEqual({ agent: "codex" });
  expect(prewarmTarget("sm:../../x")).toEqual({ size: "sm" });
  expect(prewarmTarget("")).toEqual({});
});

test("a backend that makes standbys is asked, with the size and agent, and its state is the answer", async () => {
  const p = plane();
  expect(await p.warmer.warm({ size: "sm", agent: "claude" })).toEqual({ state: "made", machineId: "m_1" });
  expect(p.posts()).toEqual([{ method: "POST", path: "/v1/prewarm", body: { size: "sm", agent: "claude" } }]);
});

test("capabilities are read once; the same target is asked again only after the renewal gap", async () => {
  const p = plane();
  await p.warmer.warm({ size: "sm", agent: "claude" });
  expect((await p.warmer.warm({ size: "sm", agent: "claude" })).state).toBe("recent");
  p.advance(PREWARM_EVERY_MS);
  await p.warmer.warm({ size: "sm", agent: "claude" });
  await p.warmer.warm({ size: "md", agent: "claude" });
  expect(p.posts()).toHaveLength(3);
  expect(p.calls.filter((c) => c.path === "/v1/capabilities")).toHaveLength(1);
});

test("force asks even when just asked (the command)", async () => {
  const p = plane();
  await p.warmer.warm({ size: "sm" });
  await p.warmer.warm({ size: "sm" }, true);
  expect(p.posts()).toHaveLength(2);
});

test("a backend without prewarm, or without the capabilities route, is never posted to, and is asked about again later", async () => {
  for (const prewarm of [false, "missing"] as const) {
    const p = plane({ prewarm });
    expect(await p.warmer.warm({ size: "sm" })).toEqual({ state: "off" });
    expect(await p.warmer.warm({ size: "sm" })).toEqual({ state: "off" });
    expect(p.posts()).toHaveLength(0);
    expect(p.calls).toHaveLength(1);
    p.advance(PREWARM_OFF_MS);
    await p.warmer.warm({ size: "sm" });
    expect(p.calls).toHaveLength(2);
  }
});

test("a plan refusal is swallowed with its code, and the next intent may ask again", async () => {
  let refuse = true;
  const p = plane({
    answer: () => {
      if (refuse) throw new CloudError(403, "this size needs a bigger plan", false, { code: "cloud_size_locked" });
      return { state: "ready" };
    },
  });
  expect(await p.warmer.warm({ size: "xl" })).toEqual({ state: "refused", code: "cloud_size_locked" });
  refuse = false;
  expect(await p.warmer.warm({ size: "xl" })).toEqual({ state: "ready" });
});

test("a failed call is not thrown", async () => {
  const p = plane({
    answer: () => {
      throw new Error("network");
    },
  });
  expect(await p.warmer.warm({})).toEqual({ state: "failed" });
});

test("the command and the tool are one row of the table", () => {
  const op = CLOUD_OPS.find((o) => o.tool === "cloud_prewarm");
  expect(op?.cli).toEqual([["prewarm"]]);
  expect(Object.keys(op!.props)).toEqual(["size", "agent"]);
  expect(op?.kind).toBe("write");
});
