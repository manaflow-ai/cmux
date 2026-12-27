import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { LAB_HOLD_MS, LAB_LEAD_MS, LAB_VARIANTS, labHoldMs, type LabGap, type LabVariant, labRound, labText, parseLabRounds, v2PauseLab } from "./cloud-journey-v2-pause-lab";
import { V2_PREFIX, type V2Call } from "./cloud-journey-v2-start";

const gap = (from_ms: number, to_ms: number, who = "cmux-host"): LabGap => ({
  from_ms, to_ms, slept_ms: to_ms - from_ms, open: { [`${who} ESTAB`]: 1 }, agents: 1, before: [],
  after: [{ ms: to_ms, dir: "out", proto: "tcp", port: 443, flags: "A", len: 0, peer: "cloudflare", who }, { ms: to_ms, dir: "in", proto: "tcp", port: 443, flags: "FA", len: 0, peer: "cloudflare", who }],
});

// One machine per variant; `wakes` says at which times a variant's machine wakes by itself.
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
      const lines = [...(wakes[v] ?? []), labHoldMs(v as LabVariant) + 9_500].map((to) => { const g = gap(from, to); from = to + 1_500; return JSON.stringify(g); });
      return { status: 200, body: { code: 0, stdout: `${refuse.has(v) ? "" : lines.join("\n")}\n`, stderr: "" } };
    }
    return { status: method === "GET" ? 404 : 200, body: { code: 0, stdout: "", stderr: "" } };
  };
  return { call, deleted, pauses };
}

// One variant at a time, so that its waits are the only ones on the clock.
const lab = (p: ReturnType<typeof plane>, variant: LabVariant) => {
  let t = 0;
  return v2PauseLab(p.call, { rounds: 1, name: "lab", variants: [variant], recorder: Buffer.from("x"), now: () => t, pause: async (ms) => { t += ms; } });
};

describe("the pause lab", () => {
  test("a sleep that our own question ended is no wake, an earlier one is, and its first packet in is named", () => {
    const out = [gap(9_000, 10_314), gap(12_000, 99_000)].map((g) => JSON.stringify(g)).join("\n");
    const r = labRound("today", 1, `${out}\nnot a line\n`, 98_200);
    expect(r.gaps.map((g) => g.slept_ms)).toEqual([1_314]);
    expect(r.asleep).toBe(true);
    expect(labText([r])).toBe('today: 1 of 1 pauses ended by themselves, 1 wakes (first wake after 1314 ms: in tcp/443 FA 0 B cloudflare cmux-host); froze 1000 to 1000 ms after it was asked; open at the freeze: {"cmux-host ESTAB":1}');
  });
  test("a machine that never slept is no pause that held", () => {
    expect(labText([labRound("cut", 1, "", 98_200)])).toBe("cut: 0 of 0 pauses ended by themselves, 0 wakes, 1 rounds without a pause; open at the freeze: {}");
  });
  test("each variant has a machine of its own, and each machine is deleted, also after a refused pause", async () => {
    const p = plane({}, new Set(["cut"]));
    const rounds = await v2PauseLab(p.call, { rounds: 3, name: "lab", variants: LAB_VARIANTS, recorder: Buffer.from("x"), now: () => 0, pause: async () => {} });
    expect(p.pauses).toEqual({ today: 3, settled: 3, cut: 3, dialing: 3, unheard: 3, hung: 3 });
    expect(p.deleted.sort()).toEqual([...LAB_VARIANTS].sort());
    expect(rounds.filter((r) => r.refused).map((r) => [r.variant, r.refused])).toEqual([1, 2, 3].map(() => ["cut", 'HTTP 402 "cloud.machine.not_running"']));
  });
  test("a wake nobody asked for is counted for its variant only", async () => {
    const p = plane({ today: [10_300, 57_000] });
    expect((await lab(p, "today"))[0]!.gaps.map((g) => g.to_ms)).toEqual([10_300, 57_000]);
    for (const v of LAB_VARIANTS.slice(1)) expect((await lab(p, v))[0]).toMatchObject({ slept: true, asleep: true, gaps: [] });
  });
  test("the recorder is stopped by its own recorded process number", async () => {
    const cmds: string[] = [];
    const p = plane({});
    await v2PauseLab(async (m, r, b: any, t) => { if (r.endsWith("/exec")) cmds.push(b.cmd[2]); return p.call(m, r, b, t); }, { rounds: 1, name: "lab", variants: ["today"], pause: async () => {}, recorder: Buffer.from("x") });
    const stop = cmds.find((c) => c.startsWith("sleep 1.5"))!;
    expect(stop).toContain('PID=$(sudo -n cat /tmp/journey-pause-lab.jsonl.pid 2>/dev/null) && sudo -n kill -TERM "$PID"');
  });

  test("the recorder writes its own process number while it runs and takes it away at its end", async () => {
    const out = path.join(mkdtempSync(path.join(tmpdir(), "pause-lab-")), "out.jsonl");
    const start = (seconds: string) => Bun.spawn(["python3", "-c", `
import runpy, socket, sys
pair = socket.socketpair()
class Quiet:  # a socket on which nothing ever arrives; needs no privilege
    fileno = lambda self: pair[0].fileno()
    __getattr__ = lambda self, name: lambda *a, **k: None
socket.AF_PACKET = 17
socket.socket = lambda *a: Quiet()
sys.argv = ["lab", "today", sys.argv[1], "0", sys.argv[2]]
runpy.run_path(PATH, run_name="__main__")`.replace("PATH", JSON.stringify(path.join(import.meta.dir, "cloud-journey-v2-pause-lab.py"))), seconds, out], { stderr: "pipe" });
    const long = start("60");
    for (let i = 0; i < 100 && !existsSync(`${out}.pid`); i++) await Bun.sleep(50);
    expect(Number(readFileSync(`${out}.pid`, "utf8"))).toBe(long.pid);
    process.kill(long.pid, "SIGTERM");
    await long.exited;
    const short = start("0.3");
    expect([await short.exited, await new Response(short.stderr).text()]).toEqual([0, ""]);
    expect(existsSync(`${out}.pid`)).toBe(false);
  }, 20_000);

  test("a pause with another number of agents than one is named and not counted", () => {
    const round = (agents: number | undefined) => labRound("today", 1, JSON.stringify({ ...gap(9_000, 12_000), agents }), 99_000);
    expect(round(2).agents).toBe(2);
    expect(labText([round(1), round(2), round(undefined)])).toStartWith("today: 1 of 1 pauses ended by themselves, 1 wakes, 2 not counted (agents running: 2, ?)");
  });

  test("the recorder counts the machine's agents by their own command line", async () => {
    const home = path.join(mkdtempSync(path.join(tmpdir(), "pause-lab-agents-")), ".cmux", "cloud-v2");
    mkdirSync(home, { recursive: true });
    writeFileSync(path.join(home, "agent.js"), "setTimeout(() => {}, 30_000)");
    const count = () => Number(Bun.spawnSync(["python3", "-c", `import importlib.util, sys
s = importlib.util.spec_from_file_location("lab", sys.argv[1]); lab = importlib.util.module_from_spec(s); s.loader.exec_module(lab)
print(lab.agents())`, path.join(import.meta.dir, "cloud-journey-v2-pause-lab.py")]).stdout.toString());
    if (process.platform !== "linux") return;
    const before = count();
    const two = [0, 1].map(() => Bun.spawn(["bun", path.join(home, "agent.js")]));
    for (let i = 0; i < 60 && count() < before + 2; i++) await Bun.sleep(50);
    expect(count()).toBe(before + 2);
    for (const p of two) p.kill();
    await Promise.all(two.map((p) => p.exited));
    expect(count()).toBe(before);
  }, 20_000);

  test("a pause says how long after its request the machine froze", () => {
    const round = (from: number) => labRound("hung", 1, JSON.stringify(gap(from, from + 200_000)), 100_000);
    expect(labText([round(LAB_LEAD_MS + 35_400), round(LAB_LEAD_MS + 1_900)])).toContain("froze 1900 to 35400 ms after it was asked");
  });

  test("hung: the agent hears the signal, then the announcement hangs; any other request is systemctl's own", () => {
    const dir = mkdtempSync(path.join(tmpdir(), "pause-lab-hung-"));
    const said = Bun.spawnSync(["python3", "-c", `import importlib.util, subprocess, sys
s = importlib.util.spec_from_file_location("lab", sys.argv[1]); lab = importlib.util.module_from_spec(s); s.loader.exec_module(lab)
lab.STAND_IN = sys.argv[2] + "/systemctl"
lab.prepare("hung"); lab.prepare("hung")
s = open(lab.STAND_IN).read(); assert "sleep 35" in s
open(lab.STAND_IN, "w").write(s.replace("/usr/bin/systemctl", "echo real").replace("sleep 35", "echo hangs"))
for a in (["kill", "-s", "USR1", "--kill-who=main", "x"], ["service-watchdogs", "no"]): print(subprocess.run([lab.STAND_IN, *a], capture_output=True, text=True).stdout.split("\\n")[:-1])`, path.join(import.meta.dir, "cloud-journey-v2-pause-lab.py"), dir]);
    expect(said.stderr.toString()).toBe("");
    expect(said.stdout.toString()).toBe("['real kill -s USR1 --kill-who=main x', 'hangs']\n['real service-watchdogs no']\n");
  });

  test("the packet that ended a sleep says how long its connection had been silent", () => {
    const g = gap(LAB_LEAD_MS + 1_000, LAB_LEAD_MS + 45_000) as LabGap;
    const woke = labRound("today", 1, JSON.stringify({ ...g, after: [{ ...g.after[0]!, dir: "in", silent_ms: 46_100 }] }), 200_000);
    expect(labText([woke])).toContain(", silent 46100 ms before");
    const said = Bun.spawnSync(["python3", "-c", `import importlib.util, sys
s = importlib.util.spec_from_file_location("lab", sys.argv[1]); lab = importlib.util.module_from_spec(s); s.loader.exec_module(lab)
seen = {}
print([lab.silence(seen, c, w, b) for c, w, b in (("a", 10, 1), ("b", 11, 2), ("a", 56, 3), ("a", 57, 50))])`, path.join(import.meta.dir, "cloud-journey-v2-pause-lab.py")]);
    expect(said.stdout.toString() + said.stderr.toString()).toBe("[None, None, 46000, 47000]\n");
  });

  test("rounds are 1 to 10", () => {
    expect(parseLabRounds("10")).toEqual({ rounds: 10, variants: [...LAB_VARIANTS] });
    for (const bad of ["", "0", "11", "x", "2:", ":cut"]) expect(() => parseLabRounds(bad)).toThrow("1 to 10");
  });
  test("a run can take some variants alone, each once", () => {
    expect(parseLabRounds("10:today,hung")).toEqual({ rounds: 10, variants: ["today", "hung"] });
    for (const bad of ["2:cute", "2:cut,cut", "2:cut,"]) expect(() => parseLabRounds(bad)).toThrow("once");
  });
  test("one machine at a time: the next is made once the last is deleted, also when one cannot be made", async () => {
    const p = plane({});
    let now = 0;
    let most = 0;
    let made = 0;
    const rounds = await v2PauseLab(async (m, r, b: any, t) => {
      if (r === `${V2_PREFIX}/v1/machines`) {
        if (++made === 2) return { status: 503, body: { code: "full" } };
        most = Math.max(most, ++now);
      }
      if (r.endsWith("/delete")) now--;
      return p.call(m, r, b, t);
    }, { rounds: 1, name: "lab", recorder: Buffer.from("x"), now: () => 0, pause: async () => {} });
    expect({ most, left: now, made }).toEqual({ most: 1, left: 0, made: LAB_VARIANTS.length });
    expect(rounds.map((r) => r.variant)).toEqual(LAB_VARIANTS.filter((v) => v !== "settled"));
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
