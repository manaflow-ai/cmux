import { describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { appStartCell } from "./cloud-chat-matrix.ts";
import { AUTHS, authBlocker, MODEL_SECRETS, rowEnv, rowJourneyArgs } from "./cloud-claude-matrix.ts";
import { judgeStubNoLogin, MODEL_PLANE_PLACEHOLDER, STUB_PLACEHOLDER_KEY, stubSessionModelVerdict } from "./cloud-journey.ts";

const sha = (v: string) => createHash("sha256").update(v).digest("hex");

// Leo, 2026-11-30: "id rather we just remove all the true calls to models cuz we've basically got a handle on what
// kinds of tools and folders they expect at this point".
describe("cloud-claude-matrix: no row calls a real model", () => {
  test("every row's journey runs the model stub; pool passes no login", () => {
    for (const auth of AUTHS) {
      const args = rowJourneyArgs(auth, "sonnet", "prod", ["--chat-timeout", "300"]);
      expect(args.slice(args.indexOf("--model"), args.indexOf("--model") + 2)).toEqual(["--model", "stub"]);
      expect(args).toContain("claude/claude-sonnet-5-5");
      expect(args.includes("--stub-login")).toBe(auth === "pool");
    }
  });

  test("pool and subscription run without any secret; api-key and team-key skip on a missing leg, not a missing key", () => {
    expect(authBlocker("pool")).toBeNull();
    expect(authBlocker("subscription")).toBeNull();
    expect(authBlocker("api-key")).toMatch(/no API-key leg/);
    expect(authBlocker("team-key")).toMatch(/no team-key leg/);
  });

  test("a row's journey never inherits a real model credential", () => {
    const env: Record<string, string> = { CMUX_DOGFOOD_STACK_EMAIL: "a@b", PATH: "/bin" };
    for (const name of MODEL_SECRETS) env[name] = "real";
    expect(Object.keys(rowEnv(env)).sort()).toEqual(["CMUX_DOGFOOD_STACK_EMAIL", "PATH"]);
  });
});

describe("cloud-chat-matrix: app-start cells", () => {
  test("Claude and Codex start on the model stub; the rest are unchanged", () => {
    expect(appStartCell("claude").args).toContain("stub");
    expect(appStartCell("codex").args).toContain("stub");
    expect(appStartCell("gemini").args).not.toContain("stub");
  });
});

describe("cloud-journey: --stub-login none", () => {
  test("passes when every request carried only the machine's own route key", () => {
    const r = judgeStubNoLogin([{ cred_sha256: sha(MODEL_PLANE_PLACEHOLDER) }, { cred_sha256: sha(STUB_PLACEHOLDER_KEY) }]);
    expect(r.error).toBeUndefined();
    expect(r.detail).toMatch(/1 on the machine's model-route placeholder, 1 on the stub settings' placeholder key/);
  });
  test("fails on a person's login, no credential, or no request", () => {
    expect(judgeStubNoLogin([{ cred_sha256: sha(STUB_PLACEHOLDER_KEY) }, { cred_sha256: sha("sk-ant-oat01-someone") }]).error).toMatch(/1 of 2/);
    expect(judgeStubNoLogin([{ cred_sha256: "" }]).error).toMatch(/1 of 1/);
    expect(judgeStubNoLogin([]).error).toMatch(/no model request/);
  });
});

describe("cloud-journey: stub session model", () => {
  const turn = (model: string, extra: Record<string, unknown> = {}) => ({ model, stream: true, side: false, tools: ["Bash"], ...extra });
  test("each chat turn must ask for the model the row asked; side requests may differ", () => {
    expect(stubSessionModelVerdict([turn("claude-opus-5-5"), turn("claude-haiku-5-5", { side: true }), turn("claude-haiku-5-5", { tools: [] })], "claude-opus-5-5").error).toBeUndefined();
    expect(stubSessionModelVerdict([turn("claude-opus-5-5"), turn("claude-sonnet-5-5")], "claude-opus-5-5").error).toMatch(/claude-sonnet-5-5/);
    expect(stubSessionModelVerdict([turn("claude-opus-5-5", { stream: false })], "claude-opus-5-5").error).toMatch(/no chat turn/);
  });
});
