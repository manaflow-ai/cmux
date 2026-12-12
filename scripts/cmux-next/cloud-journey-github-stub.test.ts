import { afterAll, describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { githubAgentAsk, JOURNEY_STUB_SCRIPT, MODEL_STUB_PY } from "./cloud-journey";

// Leo, 11-30: "id rather we just remove all the true calls to models". The journey's "GitHub by the agent (live)" cell
// runs on the model stub: the stub's turn for githubAgentAsk's prompt is the agent's one shell call, played here
// against a local bare repository (git's insteadOf stands in for github.com) and a gh that prints the PR URL.
const dir = mkdtempSync(join(tmpdir(), "journey-github-stub-"));
const sh = (cmd: string, env: Record<string, string> = {}) =>
  spawnSync("bash", ["-c", cmd], { encoding: "utf8", timeout: 60_000, env: { ...process.env, ...env } });
let pid = "";
afterAll(() => {
  if (pid) sh(`kill ${pid} 2>/dev/null; true`);
  rmSync(dir, { recursive: true, force: true });
});

async function ask(port: number, messages: unknown[]): Promise<any> {
  const r = await fetch(`http://127.0.0.1:${port}/v1/messages`, {
    method: "POST",
    headers: { "content-type": "application/json", authorization: "Bearer sk-ant-oat01-made-up" },
    body: JSON.stringify({ model: "m", max_tokens: 100, messages, tools: [{ name: "Bash", input_schema: { type: "object" } }] }),
  });
  expect(r.status).toBe(200);
  return r.json();
}

describe("the model stub plays the GitHub agent cell", () => {
  test("its shell call makes the branch, the one-line file and a draft PR; the reply is the PR URL", async () => {
    writeFileSync(join(dir, "script.json"), JSON.stringify(JOURNEY_STUB_SCRIPT));
    const up = sh(
      `cd ${dir} && (nohup python3 ${MODEL_STUB_PY} --port 0 --script script.json --nonce n0 --log log.jsonl --ready-file ready >out 2>&1 & echo $! >pid); ` +
        `for i in $(seq 50); do [ -s ready ] && break; sleep 0.2; done; cat ready; echo; cat pid`,
    );
    const [ready, p] = up.stdout.trim().split("\n");
    pid = p!;
    const port = JSON.parse(ready!).port as number;

    const sandbox = "sandbox-org/cmux-cloud-e2e";
    const a = githubAgentAsk(sandbox, "jr-abc_1");
    const first = await ask(port, [{ role: "user", content: a.prompt }]);
    const call = first.content.find((c: any) => c.type === "tool_use");
    expect(call.name).toBe("Bash");
    const command = call.input.command as string;

    // github.com/sandbox-org/cmux-cloud-e2e.git is a local bare repository with one commit on main.
    const remotes = join(dir, "remotes");
    const bare = join(remotes, `${sandbox}.git`);
    const home = join(dir, "home");
    const bin = join(dir, "bin");
    mkdirSync(home, { recursive: true });
    mkdirSync(bin, { recursive: true });
    const env = { HOME: home, GIT_CONFIG_NOSYSTEM: "1", PATH: `${bin}:${process.env.PATH}` };
    expect(sh(`git init -q --bare -b main ${bare} && w=$(mktemp -d) && git -C "$w" init -q -b main && echo hi >"$w/README.md" && ` +
      `git -C "$w" add . && git -C "$w" -c user.name=t -c user.email=t@t commit -q -m init && git -C "$w" push -q ${bare} main && ` +
      `git config --global url.file://${remotes}/.insteadOf https://github.com/`, env).status).toBe(0);
    writeFileSync(join(bin, "gh"), `#!/bin/sh\necho "$*" > ${dir}/gh-args\necho https://github.com/${sandbox}/pull/42\n`);
    chmodSync(join(bin, "gh"), 0o755);

    const run = sh(command, env);
    expect(run.stderr).toBe("");
    expect(run.status).toBe(0);
    expect(sh(`git -C ${bare} show ${a.branch}:${a.file}`).stdout).toBe(`${a.line}\n`);
    const gh = sh(`cat ${dir}/gh-args`).stdout;
    expect(gh).toContain("pr create --draft --base main");
    expect(gh).toContain(`--head ${a.branch}`);

    const second = await ask(port, [
      { role: "user", content: a.prompt },
      { role: "assistant", content: [call] },
      { role: "user", content: [{ type: "tool_result", tool_use_id: call.id, content: run.stdout }] },
    ]);
    expect(second.content.map((c: any) => c.text ?? "").join("")).toBe(`https://github.com/${sandbox}/pull/42`);
  });
});
