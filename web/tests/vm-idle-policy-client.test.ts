import { describe, expect, test } from "bun:test";
import { readdirSync, readFileSync, statSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { decisionFrom, platformVmIdlePolicy, VM_IDLE_POLICY_PATH } from "../services/vms/idlePolicyClient";

// The idle-pause policy lives in the Cloud platform. This pins the client: what
// it sends, and that anything but a well-formed answer is unknown, which never
// pauses. Leo: "our algorithms absolutely must be private."

const VM = "fs-1";
const T0 = Date.parse("2026-10-21T12:00:00Z");

function fakeFetch(answer: (body: Record<string, unknown>) => Response | Promise<Response>) {
  const calls: { url: string; init: RequestInit; body: Record<string, unknown> }[] = [];
  const fetchImpl = async (url: string, init: RequestInit) => {
    const body = JSON.parse(String(init.body)) as Record<string, unknown>;
    calls.push({ url, init, body });
    return answer(body);
  };
  return { calls, fetchImpl };
}

const input = {
  providerVmId: VM,
  minutes: 30,
  probeStdout: "{\"v\":1}",
  previous: null,
  lastApiActivityAt: null,
  privateAddressKnown: true,
  now: T0,
};

describe("idle policy client", () => {
  test("asks the platform with the deployment's token and returns its script and decision", async () => {
    const observation = { providerVmId: VM, idleSince: T0, observedAt: T0, cpuBusyMs: 12 };
    const { calls, fetchImpl } = fakeFetch((body) =>
      body.op === "probe_script"
        ? Response.json({ script: "print(1)", timeout_ms: 20_000 })
        : Response.json({ pause: false, reason: "idle", observation }),
    );
    const policy = platformVmIdlePolicy({ baseUrl: "https://platform.test", token: async () => "oidc", fetchImpl });
    expect(await policy.probeScript()).toEqual({ script: "print(1)", timeoutMs: 20_000 });
    expect(await policy.decide(input)).toEqual({ pause: false, reason: "idle", observation });
    expect(calls.map((c) => c.url)).toEqual([`https://platform.test${VM_IDLE_POLICY_PATH}`, `https://platform.test${VM_IDLE_POLICY_PATH}`]);
    expect((calls[0].init.headers as Record<string, string>).authorization).toBe("Bearer oidc");
    expect(calls[1].body).toMatchObject({ op: "decide", provider_vm_id: VM, minutes: 30, probe_stdout: "{\"v\":1}", private_address_known: true, now: T0 });
  });

  test("a refused, failed or malformed answer is unknown and never pauses", async () => {
    const answers: (() => Response | Promise<Response>)[] = [
      () => new Response("no", { status: 401 }),
      () => Promise.reject(new Error("connection reset")),
      () => new Response("not json"),
      () => Response.json({ pause: "yes", reason: "idle_timeout" }),
      () => Response.json({ pause: true, reason: "idle_timeout", observation: { providerVmId: "fs-other", idleSince: T0, observedAt: T0 } }),
    ];
    for (const answer of answers) {
      const { fetchImpl } = fakeFetch(answer);
      const policy = platformVmIdlePolicy({ baseUrl: "https://platform.test", token: async () => "oidc", fetchImpl });
      expect(await policy.decide(input)).toEqual({ pause: false, reason: "unknown:policy", observation: null });
      expect(await policy.probeScript()).toBeNull();
    }
  });

  test("a script with a bad timeout is no script; oversized probe output is unknown without a call", async () => {
    const { calls, fetchImpl } = fakeFetch(() => Response.json({ script: "print(1)", timeout_ms: 10 * 60_000 }));
    const policy = platformVmIdlePolicy({ baseUrl: "https://platform.test", token: async () => "oidc", fetchImpl });
    expect(await policy.probeScript()).toBeNull();
    expect(await policy.decide({ ...input, probeStdout: "x".repeat(17 * 1024) })).toEqual({ pause: false, reason: "unknown:probe", observation: null });
    expect(calls).toHaveLength(1);
  });

  test("decisionFrom passes a well-formed answer through and turns none into unknown", () => {
    expect(decisionFrom({ pause: true, reason: "idle_timeout", observation: null }, VM)).toEqual({ pause: true, reason: "idle_timeout", observation: null });
    expect(decisionFrom(null, VM)).toEqual({ pause: false, reason: "unknown:policy", observation: null });
  });
});

describe("the idle policy stays out of this repo", () => {
  // The guest probe script, the thresholds and the decision are served by the platform.
  const forbidden = ["VM_IDLE_PROBE_SCRIPT", "decideVmIdlePause", "parseVmIdleProbe", "VM_IDLE_CPU_BUSY_CORES", "VM_IDLE_OBSERVATION_MAX_GAP_MS"];
  const self = fileURLToPath(import.meta.url);
  const root = path.resolve(path.dirname(self), "..");
  const files: string[] = [];
  const walk = (dir: string) => {
    for (const name of readdirSync(dir)) {
      if (name === "node_modules" || name.startsWith(".")) continue;
      const full = path.join(dir, name);
      if (statSync(full).isDirectory()) walk(full);
      else if (/\.(ts|tsx|md)$/.test(name) && full !== self) files.push(full);
    }
  };
  walk(path.join(root, "services"));
  walk(path.join(root, "app"));

  test("no web source defines the probe script or the decision", () => {
    const hits = files.flatMap((file) => {
      const text = readFileSync(file, "utf8");
      return forbidden.filter((name) => text.includes(name)).map((name) => `${path.relative(root, file)}: ${name}`);
    });
    expect(hits).toEqual([]);
  });
});
