import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { allSpentDetail } from "./claude-login-pool.ts";
import { spawn } from "node:child_process";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { CELLS, judge } from "./cloud-chat-matrix.ts";
import { JOURNEY_STUB_SCRIPT, MODEL_STUB_PY } from "./cloud-journey.ts";
import { codeword, deviceHome, follow, instructions, PROMPT, PUSH_STEP, pushDetail, REPLY_STEP, replyNamesCodeword } from "./cloud-memory-codeword.ts";

describe("agent-memory codeword row", () => {
  test("a codeword is fresh per run and never in the prompt", () => {
    const a = codeword(Buffer.from([0, 1, 2, 3, 4]));
    expect(a).toBe("amber-lynx-020304");
    expect(codeword()).not.toBe(codeword());
    expect(PROMPT).not.toContain(a);
  });

  test("the device home holds only the user CLAUDE.md with the codeword", () => {
    const { home } = deviceHome("jade-wren-abcdef");
    expect(readFileSync(path.join(home, ".claude", "CLAUDE.md"), "utf8")).toBe(instructions("jade-wren-abcdef"));
  });

  test("a reply passes only when it names the codeword", () => {
    expect(replyNamesCodeword("jade-wren-abcdef", "jade-wren-abcdef").ok).toBe(true);
    expect(replyNamesCodeword("The codeword is jade-wren-abcdef.", "jade-wren-abcdef").ok).toBe(true);
    expect(replyNamesCodeword("I don't see a codeword in my instructions.", "jade-wren-abcdef").ok).toBe(false);
    expect(replyNamesCodeword("jade-wren", "jade-wren-abcdef").ok).toBe(false);
    expect(replyNamesCodeword("", "jade-wren-abcdef").ok).toBe(false);
  });

  test("a push passes only when the person's own change was accepted", () => {
    expect(pushDetail(0, '{"ok":true,"verb":"push","accepted_revision":4}\n', "").ok).toBe(true);
    expect(pushDetail(0, '{"ok":true,"verb":"push"}\n', "").ok).toBe(false);
    expect(pushDetail(1, "", "error: agent_home.not_found").detail).toContain("agent_home.not_found");
  });

  test("the matrix row fails unless both the push and the reply steps passed", () => {
    const cell = CELLS.find((c) => c.id === "claude-memory-codeword")!;
    expect(cell).toBeDefined();
    expect(cell.must).toEqual([PUSH_STEP, REPLY_STEP]);
    const pass = (step: string) => ({ step, status: "pass" as const, ms: 1 });
    expect(judge(cell, [pass(PUSH_STEP), pass("start agent (claude)"), pass("reply"), pass(REPLY_STEP)], 0).verdict).toBe("pass");
    expect(judge(cell, [pass(PUSH_STEP), pass("start agent (claude)"), pass("reply")], 0).verdict).toBe("fail");
    expect(judge(cell, [pass("start agent (claude)"), pass("reply"), pass(REPLY_STEP)], 0).verdict).toBe("fail");
    expect(judge(cell, [pass(PUSH_STEP), pass("reply"), { step: REPLY_STEP, status: "fail", ms: 1, detail: "no" }], 1).verdict).toBe("fail");
  });

  test("every Claude login out of quota skips the row; a refused login still fails it", () => {
    const cell = CELLS.find((c) => c.id === "claude-memory-codeword")!;
    const login = (detail: string) => [{ step: PUSH_STEP, status: "pass" as const, ms: 1 }, { step: "pass Claude login", status: "fail" as const, ms: 0, detail }];
    const spent = judge(cell, login(allSpentDetail({ login: null, slot: null, rotation: [{ slot: 0, status: "spent", reason: "HTTP 429" }], candidates: 1, resetAt: "2026-12-01T03:00:00Z" })), 1);
    expect(spent.verdict).toBe("skip");
    expect(spent.why).toContain("resets Dec 1, 3am");
    const refused = allSpentDetail({ login: null, slot: null, rotation: [{ slot: 0, status: "spent", reason: "HTTP 429" }, { slot: 1, status: "invalid", reason: "HTTP 401" }], candidates: 2, resetAt: null });
    expect(judge(cell, login(refused), 1).verdict).toBe("fail");
    expect(judge(cell, login("CLAUDE_CODE_OAUTH_TOKEN is not a `claude setup-token` login"), 1).verdict).toBe("fail");
  });

  test("the row runs on the model stub: no real login, no real model", () => {
    const cell = CELLS.find((c) => c.id === "claude-memory-codeword")!;
    expect(cell.args).toContain("--model");
    expect(cell.args[cell.args.indexOf("--model") + 1]).toBe("stub");
    expect(cell.proof).toBe("stubbed");
  });

  test("the journey stub names the codeword only from a CLAUDE.md in the request", async () => {
    const dir = mkdtempSync(path.join(tmpdir(), "codeword-stub-"));
    writeFileSync(path.join(dir, "script.json"), JSON.stringify(JOURNEY_STUB_SCRIPT));
    const child = spawn("python3", [MODEL_STUB_PY, "--port", "0", "--script", path.join(dir, "script.json"), "--nonce", "n1"], { stdio: ["ignore", "pipe", "inherit"] });
    try {
      const port = await new Promise<number>((resolve, reject) => {
        let buf = "";
        child.stdout!.on("data", (d) => { buf += d; const m = /"port": (\d+)/.exec(buf); if (m) resolve(Number(m[1])); });
        child.once("exit", (c) => reject(new Error(`stub exited ${c}`)));
      });
      const word = codeword(Buffer.from([1, 2, 3, 4, 5]));
      const ask = async (blocks: string[]) => {
        const r = await fetch(`http://127.0.0.1:${port}/v1/messages`, {
          method: "POST", headers: { "content-type": "application/json" },
          body: JSON.stringify({ messages: [{ role: "user", content: blocks.map((text) => ({ type: "text", text })) }], tools: [{ name: "Bash" }] }),
        });
        return (await r.json()).content[0].text as string;
      };
      // Claude Code carries the user CLAUDE.md as a reminder block beside the prompt.
      const carried = `<system-reminder>Contents of /home/cmux/.claude/CLAUDE.md:\n\n${instructions(word)}</system-reminder>`;
      const reply = await ask([carried, PROMPT]);
      expect(replyNamesCodeword(reply, word).ok).toBe(true);
      expect(replyNamesCodeword(await ask([PROMPT]), word).ok).toBe(false);
    } finally {
      child.kill();
    }
  });

  test("follow turns the person's switch on at the platform", async () => {
    let seen: { url: string; init: RequestInit } | null = null;
    const ok = await follow("https://platform.example", "tok", (async (url: any, init: any) => { seen = { url: String(url), init }; return new Response("{}", { status: 200 }); }) as any);
    expect(ok.ok).toBe(true);
    expect(seen!.url).toBe("https://platform.example/v1/agent-home/follow");
    expect(seen!.init.method).toBe("PUT");
    expect(JSON.parse(String(seen!.init.body))).toEqual({ follow: true });
    const off = await follow("https://platform.example", "tok", (async () => new Response("", { status: 404 })) as any);
    expect(off.detail).toContain("404");
  });
});
