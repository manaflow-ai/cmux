import { expect, test } from "bun:test";
import { Api, warmSpareOnly } from "./cloud-journey";

const api = { origin: "https://example.invalid", bearer: "t", team: "team-a" } as unknown as Api;

test("warmSpareOnly warms with no login and waits for the named spare's ready", async () => {
  const sent: Record<string, unknown>[] = [];
  const waited: Array<[string, string | undefined]> = [];
  const got = await warmSpareOnly({
    api, cmux: "cmux", stateDir: "/tmp/x", installToken: "i", request: { platform: "p", account: "u/t" }, wireTeam: "team-b",
    warm: async (_c, _a, _s, _i, request) => { sent.push(request); return { machine: "vm_1" }; },
    ready: async (a, machine) => { waited.push([machine, (a as any).team]); return {}; },
  });
  expect(got.spare).toBe("vm_1");
  expect(got.ready).toBe(true);
  expect(sent).toEqual([{ platform: "p", account: "u/t" }]);
  expect(waited).toEqual([["vm_1", "team-b"]]);
});

test("warmSpareOnly names no spare when the warm names none, and reports a ready wait that ran out", async () => {
  const none = await warmSpareOnly({ api, cmux: "c", stateDir: "/tmp/x", installToken: "i", request: {}, warm: async () => ({ reason: "none" }), ready: async () => { throw new Error("unreached"); } });
  expect(none).toMatchObject({ spare: null, ready: false });
  const late = await warmSpareOnly({ api, cmux: "c", stateDir: "/tmp/x", installToken: "i", request: {}, warm: async () => ({ machine: "vm_2" }), ready: async () => { throw new Error("not ready within 120000 ms"); } });
  expect(late).toMatchObject({ spare: "vm_2", ready: false });
});
