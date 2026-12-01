// The journey's model stub acts like the provider: an error string is never a reply, and the provider's 429 and 529
// answers run the agent's retry path. Leo, 2026-12-01: "btw how reliable is this?" and "we can just mock anthopic tho".
import { describe, expect, test } from "bun:test";
import { spawn, spawnSync } from "node:child_process";
import path from "node:path";
import { errorTextReply, STUB_RETRY_FAULTS, stubFaultsProgram, stubRetryVerdict } from "./cloud-journey";

describe("errorTextReply", () => {
  test("the error strings seen as replies are errors", () => {
    for (const t of [
      "API Error: 400 No cmux inference gateway is online for this team, so this machine has no model login to use.",
      "Not logged in · Please run /login",
      "Claude is not signed in here.",
      "API Error: Request rejected (429) · no non-exhausted claude accounts available",
      "Invalid API key · Fix external API key",
      "Error: connect ECONNREFUSED 127.0.0.1:443",
      "Credit balance is too low",
    ]) expect(errorTextReply(t)).not.toBeNull();
  });
  test("answers are not errors", () => {
    for (const t of [
      "Stub reply c2ff0f0efa1e. The tool printed c2ff0f0efa1e-tool.",
      "I am on Earth.",
      "The function returns an error code when the file is missing.",
      "",
    ]) expect(errorTextReply(t)).toBeNull();
  });
});

describe("stubRetryVerdict", () => {
  const row = (o: Record<string, unknown>) => JSON.stringify({ method: "POST", path: "/v1/messages", tools: ["Bash"], ...o });
  test("both faults then a turn: retried", () => {
    const log = [row({ fault: { status: 429 } }), row({ fault: { status: 529 } }), row({ step: 0 }), row({ step: 1 })].join("\n");
    expect(stubRetryVerdict(log).ok).toBe(true);
  });
  test("no request after the faults: did not retry", () => {
    const v = stubRetryVerdict([row({ fault: { status: 429 } }), row({ fault: { status: 529 } })].join("\n"));
    expect(v.ok).toBe(false);
    expect(v.detail).toContain("did not retry");
  });
  test("a fault never answered is named", () => {
    const v = stubRetryVerdict([row({ fault: { status: 429 } }), row({ step: 0 })].join("\n"));
    expect(v.ok).toBe(false);
    expect(v.detail).toContain("529");
  });
  test("side requests do not count", () => {
    const v = stubRetryVerdict([row({ fault: { status: 429 } }), row({ fault: { status: 529 } }), row({ side: true })].join("\n"));
    expect(v.ok).toBe(false);
  });
});

describe("stubFaultsProgram against the shared stub", () => {
  test("queues both faults and the stub answers them in order, in the Anthropic error shape", async () => {
    const stubPath = path.resolve(import.meta.dir, "../../tests/fixtures/model-stub/model_stub.py");
    const proc = spawn("python3", [stubPath, "--port", "0", "--nonce", "n1"], { stdio: ["ignore", "pipe", "inherit"] });
    try {
      const port = await new Promise<string>((resolve, reject) => {
        let out = "";
        proc.stdout!.on("data", (d) => {
          out += d;
          const m = /"port": (\d+)/.exec(out);
          if (m) resolve(m[1]);
        });
        proc.on("exit", () => reject(new Error(`stub exited: ${out}`)));
      });
      const r = spawnSync("bash", ["-c", stubFaultsProgram(port)], { encoding: "utf8" });
      expect(r.stdout).toContain(`@@faults ${STUB_RETRY_FAULTS.length}`);
      const ask = () => fetch(`http://127.0.0.1:${port}/v1/messages`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-api-key": "made-up" },
        body: JSON.stringify({ model: "m", max_tokens: 10, messages: [{ role: "user", content: "hi" }], tools: [{ name: "Bash", input_schema: { type: "object" } }] }),
      });
      const first = await ask();
      expect(first.status).toBe(429);
      expect((await first.json()).error.type).toBe("rate_limit_error");
      const second = await ask();
      expect(second.status).toBe(529);
      expect((await second.json()).error.type).toBe("overloaded_error");
      expect((await ask()).status).toBe(200);
    } finally {
      proc.kill();
    }
  });
});
