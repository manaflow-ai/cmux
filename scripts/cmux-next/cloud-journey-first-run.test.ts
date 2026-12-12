import { expect, test } from "bun:test";
import { AGENT_PATH, authDetail, authReading, MACHINE_AUTH, flowCommand, flowDetail, flowProblem, flowReceipts, forkProblem, forkJobReading, FORK_JOB, forkRetryable, PLACEHOLDER, PLANT_LOGINS, UNPLANT_LOGINS, sections, showsDeviceCode, urlHosts } from "./cloud-journey-first-run.ts";

const out = [
  "@@first-run flow claude",
  "Opening browser to sign in…",
  "If the browser didn't open, visit: https://claude.ai/oauth/authorize?code=true&client_id=abc&state=SECRET",
  "@@first-run exit claude 124",
  "@@first-run flow codex",
  "Follow these steps to sign in with ChatGPT using device code authorization:",
  "1. Open this link in your browser https://auth.openai.com/codex/device",
  "2. Enter this one-time code ABCD-12345",
  "@@first-run exit codex 124",
  "@@first-run status claude",
  '{"status":"signed_out"}',
  "@@first-run status codex",
  '{"status":"signed_out"}',
  "@@first-run status gemini",
  '{"error":{"code":"unsupported"}}',
  "@@first-run list gemini",
  '{"ways":["api_key"]}',
  "@@first-run end",
].join("\n");

test("sections split by marker", () => {
  const s = sections(out);
  expect(s.get("flow claude")).toContain("claude.ai");
  expect(s.get("list gemini")).toContain("api_key");
});

test("URLs keep host and path only, never the query", () => {
  expect(urlHosts("go https://claude.ai/oauth/authorize?state=SECRET now")).toEqual(["claude.ai/oauth/authorize"]);
  expect(flowDetail(out)).not.toContain("SECRET");
});

test("device codes are detected and never kept", () => {
  expect(showsDeviceCode("code ABCD-12345")).toBe(true);
  expect(flowDetail(out)).not.toContain("ABCD-12345");
});

test("each flow is the provider's own host", () => {
  const [claude, codex] = flowReceipts(out);
  expect(claude.own_host).toBe(true);
  expect(codex.own_host).toBe(true);
  expect(codex.device_code).toBe(true);
  expect(claude.status).toBe("signed_out");
  expect(flowProblem(out)).toBeNull();
  expect(flowDetail(out)).toContain('gemini ways ["api_key"]');
});

test("a sign-in through another host fails", () => {
  const bad = out.replace("https://claude.ai/oauth", "https://login.example.com/oauth");
  expect(flowProblem(bad)).toContain("login.example.com");
});

test("a CLI missing on the VM is said, not failed", () => {
  const missing = "@@first-run missing codex\n@@first-run end";
  expect(flowReceipts(missing)[1].installed).toBe(false);
  expect(flowProblem(missing)).toBeNull();
});

test("flowCommand never reads a login file", () => {
  expect(flowCommand()).not.toMatch(/\.credentials|auth\.json|cat /);
});

test("machine-auth readings: names only, and the fork verdict", () => {
  const holding = authReading('{"cloud_vm":true,"agents":{"claude":{"key":"placeholder"},"codex":{"key":"placeholder"}},"credential_env":[],"login_files":[{"path":"~/.claude/.credentials.json","agent":"claude","kind":"file"}],"holds_credential":true,"ok":false}');
  expect(holding.holds).toEqual(["(machine)"]);
  expect(holding.login_files).toEqual(["claude:.credentials.json"]);
  expect(forkProblem(holding)).toContain("holds a provider login");
  const none = authReading('{"cloud_vm":true,"agents":{"claude":{},"codex":{}},"credential_env":[],"login_files":[],"holds_credential":false,"ok":true}');
  expect(forkProblem(authReading('{"credential_env":["CLAUDE_CODE_OAUTH_TOKEN"],"login_files":[],"holds_credential":true}'))).toContain("CLAUDE_CODE_OAUTH_TOKEN");
  expect(forkProblem(none)).toBeNull();
  expect(authDetail(none)).toContain("holds a credential: none");
});

test("machine-auth that exits non-zero is still read once, and no JSON is an error", () => {
  const r = authReading('{"login_files":[{"path":"~/.codex/auth.json","agent":"codex","kind":"file"}],"credential_env":[],"holds_credential":true,"ok":false}\n\n@@first-run exit machine-auth 1');
  expect(r.login_files).toEqual(["codex:auth.json"]);
  expect(() => authReading("acpmux: command not found\n@@first-run exit machine-auth 127")).toThrow("machine-auth printed no JSON");
  expect(MACHINE_AUTH).not.toContain("||");
});

test("the flows run with the login profile's PATH and the image's launchers", () => {
  expect(flowCommand().startsWith(AGENT_PATH)).toBe(true);
  expect(AGENT_PATH).toContain("/etc/cmux");
});

test("a coloured link keeps its path clean", () => {
  expect(urlHosts("open \x1b[94mhttps://auth.openai.com/codex/device\x1b[0m now")).toEqual(["auth.openai.com/codex/device"]);
});

test("a fork still being made is asked again; a refusal is not", () => {
  expect(forkRetryable(404, {})).toBe(true);
  expect(forkRetryable(503, { _tag: "MachineUnavailable", code: "mutation.indeterminate" })).toBe(true);
  expect(forkRetryable(403, { code: "forbidden" })).toBe(false);
  expect(forkRetryable(200, { id: "vm_x" })).toBe(false);
});

test("planted logins hold no token and never overwrite or remove a real one", () => {
  expect(PLANT_LOGINS).toContain(PLACEHOLDER);
  expect(PLANT_LOGINS).toContain('[ ! -e "$HOME/.claude/.credentials.json" ]');
  expect(UNPLANT_LOGINS).toContain(`grep -q "${PLACEHOLDER}"`);
});

test("a fork's one job: its frames are read, a failed login scrub or no frame is a problem", () => {
  expect(FORK_JOB).toContain("acpmux sub-fork-job");
  expect(FORK_JOB).toContain('"command":"true"');
  const ok = forkJobReading('{"base":"abc"}\n{"done":{"exit":0,"patch":""}}\n\n@@first-run exit sub-fork-job 0');
  expect(ok).toEqual({ problem: null, detail: "base, done exit 0" });
  const scrub = forkJobReading('{"error":"workload.login_scrub_failed: could not remove .claude"}\n@@first-run exit sub-fork-job 0');
  expect(scrub.problem).toContain("login_scrub_failed");
  expect(forkJobReading("acpmux: unknown command\n@@first-run exit sub-fork-job 2").problem).toContain("no frame");
});
