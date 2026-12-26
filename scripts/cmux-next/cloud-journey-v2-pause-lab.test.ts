import { describe, expect, test } from "bun:test";
import path from "node:path";
import { LAB_HOLD_MS, LAB_VARIANTS, type LabGap, labRound, labText, parseLabRounds, v2PauseLab } from "./cloud-journey-v2-pause-lab";
import { V2_PREFIX, type V2Call } from "./cloud-journey-v2-start";

const gap = (from_ms: number, to_ms: number, who = "cmux-host"): LabGap => ({
  from_ms, to_ms, slept_ms: to_ms - from_ms, open: { [`${who} ESTAB`]: 1 }, before: [],
  after: [{ ms: to_ms, dir: "out", proto: "tcp", port: 443, flags: "A", len: 0, peer: "cloudflare", who }, { ms: to_ms, dir: "in", proto: "tcp", port: 443, flags: "FA", len: 0, peer: "cloudflare", who }],
});

// Four machines; `wakes` says at which times a variant's machine wakes by itself.
function plane(wakes: Partial<Record<string, number[]>>, refuse = new Set<string>()) {
  const variant = new Map<string, string>();
  const deleted: string[] = [];
  const pauses: Record<string, number> = {};
  const call: V2Call = async (method, route, body: any) => {
    const r = route.slice(V2_PREFIX.length);
    if (r === "/v1/machines") {
      const v = body.name.split(" ").at(-1);
      variant.set(`m_${v}`, v);
      return { status: 200, body: { machine: { id: `m_${v}` } } };
    }
    const [, id, what] = /^\/v1\/machines\/(\w+)(?:\/(\w+))?$/.exec(r)!;
    const v = variant.get(id!)!;
    if (what === "delete") return deleted.push(v), { status: 200, body: {} };
    if (what === "pause") return (pauses[v] = (pauses[v] ?? 0) + 1), refuse.has(v) ? { status: 402, body: { code: "cloud.machine.not_running" } } : { status: 200, body: {} };
    if (what === "exec" && body.cmd[2].startsWith("sleep 1.5")) {
      let from = 9_000;
      const lines = [...(wakes[v] ?? []), LAB_HOLD_MS + 9_500].map((to) => { const g = gap(from, to); from = to + 1_500; return JSON.stringify(g); });
      return { status: 200, body: { code: 0, stdout: `${refuse.has(v) ? "" : lines.join("\n")}\n`, stderr: "" } };
    }
    return { status: method === "GET" ? 404 : 200, body: { code: 0, stdout: "", stderr: "" } };
  };
  // One clock for all four: each waits by itself, so time is counted per machine from its own waits.
  return { call, deleted, pauses };
}

const lab = (p: ReturnType<typeof plane>, rounds: number) => {
  let waited = 0;
  return v2PauseLab(p.call, { rounds, name: "lab", recorder: Buffer.from("x"), now: () => waited, pause: async (ms) => { waited += ms; } });
};

describe("the pause lab", () => {
  test("a sleep that our own question ended is no wake, an earlier one is, and its first packet in is named", () => {
    const out = [gap(9_000, 10_314), gap(12_000, 99_000)].map((g) => JSON.stringify(g)).join("\n");
    const r = labRound("today", 1, `${out}\nnot a line\n`, 98_200);
    expect(r.gaps.map((g) => g.slept_ms)).toEqual([1_314]);
    expect(r.asleep).toBe(true);
    expect(labText([r])).toBe("today: 1 of 1 pauses ended by themselves, 1 wakes (first wake after 1314 ms: in tcp/443 FA 0 B cloudflare cmux-host)");
  });
  test("a machine that never slept is no pause that held", () => {
    expect(labText([labRound("cut", 1, "", 98_200)])).toBe("cut: 0 of 0 pauses ended by themselves, 0 wakes, 1 rounds without a pause");
  });
  test("each variant has a machine of its own, and each machine is deleted, also after a refused pause", async () => {
    const p = plane({}, new Set(["cut"]));
    const rounds = await v2PauseLab(p.call, { rounds: 3, name: "lab", variants: LAB_VARIANTS, recorder: Buffer.from("x"), now: () => 0, pause: async () => {} });
    expect(p.pauses).toEqual({ today: 3, settled: 3, cut: 3, unheard: 3 });
    expect(p.deleted.sort()).toEqual([...LAB_VARIANTS].sort());
    expect(rounds.filter((r) => r.refused).map((r) => [r.variant, r.refused])).toEqual([1, 2, 3].map(() => ["cut", 'HTTP 402 "cloud.machine.not_running"']));
  });
  test("a wake nobody asked for is counted for its variant only", async () => {
    const p = plane({ today: [10_300, 57_000] });
    const rounds = (await v2PauseLab(p.call, { rounds: 1, name: "lab", variants: ["today"], recorder: Buffer.from("x"), ...(() => { let t = 0; return { now: () => t, pause: async (ms: number) => { t += ms; } }; })() }));
    expect(rounds[0]!.gaps.map((g) => g.to_ms)).toEqual([10_300, 57_000]);
    expect((await lab(plane({}), 1)).every((r) => r.gaps.length === 0)).toBe(true);
  });
  test("rounds are 1 to 10", () => {
    expect(parseLabRounds("10")).toBe(10);
    for (const bad of ["", "0", "11", "x"]) expect(() => parseLabRounds(bad)).toThrow("1 to 10");
  });
  test("the recorder reads a frame's headers and names no address", () => {
    const py = `
import importlib.util, json, sys
s = importlib.util.spec_from_file_location("lab", sys.argv[1]); lab = importlib.util.module_from_spec(s); s.loader.exec_module(lab)
tcp = bytes.fromhex("01bb9c40" "00000001" "00000002" "5011" "0000" "0000" "0000")
v4 = bytes.fromhex("4500" "0028" "0000" "0000" "4006" "0000" "68100001" "0a000002") + tcp
v6 = bytes.fromhex("60000000" "0014" "0640") + bytes.fromhex("26064700" + "00" * 11 + "01") + bytes.fromhex("fd" + "00" * 15) + tcp
eth = bytes(12)
print(json.dumps([lab.parse(eth + b"\\x08\\x00" + v4), lab.parse(eth + b"\\x86\\xdd" + v6), lab.parse(eth + b"\\x08\\x06" + bytes(28)), lab.kind("104.16.0.1"), lab.kind("2606:4700::1"), lab.kind("10.0.0.2"), lab.kind("8.8.8.8")]))
`;
    const r = Bun.spawnSync(["python3", "-I", "-c", py, path.join(import.meta.dir, "cloud-journey-v2-pause-lab.py")]);
    expect(r.stderr.toString()).toBe("");
    const got = JSON.parse(r.stdout.toString());
    expect(got[0]).toEqual(["tcp", "104.16.0.1", 443, "10.0.0.2", 40000, "FA", 0]);
    expect([got[1][0], got[1][2], got[1][5], got[1][6]]).toEqual(["tcp", 443, "FA", 0]);
    expect(got.slice(2)).toEqual([["arp", null, 0, null, 0, "", 0], "cloudflare", "cloudflare", "local", "other"]);
  });
});
