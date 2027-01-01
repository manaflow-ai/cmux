import { expect, test } from "bun:test";
import type { ChatAccounts } from "./chatAccounts";
import { applyFamilyAccountPick, applySessionAccountPick } from "./quickModelMenuModel";

function accounts(active: string | undefined, refuse = true): ChatAccounts {
  return {
    list: async () => ({ accounts: [], family: "codex", ...(active ? { active, scope: "family" } : {}) }),
    set: async () => {
      if (refuse) throw new Error("route.unavailable");
    },
    setDefault: async () => {},
  };
}

// A Codex account signed in from the picker becomes the family default (acpmux account_sign_in.rs):
// a refused chat switch onto that same account is no failure, so no "Couldn't switch account".
test("a refused switch onto the account the chat already runs on is not a failure", async () => {
  const warn = console.warn;
  console.warn = () => {};
  try {
    expect(await applySessionAccountPick(accounts("codex-3"), "chat-1", "codex-3", "codex")).toBe(true);
    expect(await applySessionAccountPick(accounts("codex-login"), "chat-1", "codex-3", "codex")).toBe(false);
    expect(await applySessionAccountPick(accounts(undefined), "chat-1", null, "codex")).toBe(false);
  } finally {
    console.warn = warn;
  }
  expect(await applySessionAccountPick(accounts(undefined, false), "chat-1", "codex-3", "codex")).toBe(true);
});

test("New Tab confirms a default committed before the switch reply failed", async () => {
  const calls: string[] = [];
  const transport: ChatAccounts = {
    ...accounts(undefined),
    setDefault: async (family, route) => {
      calls.push(`save:${family}:${route}`);
      throw Object.assign(new Error("missing reply"), { code: "native.timed_out" });
    },
    listFamily: async (family) => {
      calls.push(`read:${family}`);
      return { accounts: [], family, active: "claude-work", scope: "family" };
    },
  };
  expect(await applyFamilyAccountPick(transport, "claude", "claude-work")).toBe(true);
  expect(calls).toEqual(["save:claude:claude-work", "read:claude"]);
});

test("a failed family switch does not accept inherited, wrong-family or unknown readback", async () => {
  const originalWarn = console.warn;
  const warnings: unknown[][] = [];
  console.warn = (...args: unknown[]) => warnings.push(args);
  try {
    const transport: ChatAccounts = {
      ...accounts(undefined),
      setDefault: async () => {
        throw Object.assign(new Error("private account label and local path"), { code: -32603 });
      },
    };
    for (const readback of [
      { family: "claude", scope: "global", active: "claude-work" },
      { family: "codex", scope: "family", active: "claude-work" },
      { family: "claude", scope: "family", active: "claude-home" },
    ]) {
      expect(await applyFamilyAccountPick({
        ...transport,
        listFamily: async () => ({ accounts: [], ...readback }),
      }, "claude", "claude-work")).toBe(false);
    }
    expect(await applyFamilyAccountPick({
      ...transport,
      listFamily: async () => { throw new Error("listing failed"); },
    }, "claude", "claude-work")).toBe(false);
    expect(warnings).toEqual(Array.from({ length: 4 }, () => [
      "account menu: setting the family default failed", "daemon_error",
    ]));
  } finally {
    console.warn = originalWarn;
  }
});

test("uniqueHarnesses keeps gemini and antigravity separate when both share the Antigravity name", async () => {
  const { uniqueHarnesses } = await import("./modelPickerModel");
  const { isEffortOption } = await import("./heldOptions");
  const list = uniqueHarnesses([
    {
      id: "gemini",
      name: "Antigravity",
      family: "gemini",
      unavailable: "unavailable",
      models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon" }],
    },
    {
      id: "antigravity",
      name: "Antigravity",
      family: "antigravity",
      models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon", efforts: ["low", "medium", "high", "xhigh"] }],
    },
  ]);
  expect(list.map((entry) => entry.id)).toEqual(["gemini", "antigravity"]);
  const agy = list.find((entry) => entry.id === "antigravity")!;
  expect(agy.unavailable).toBeUndefined();
  expect(agy.models.find((m) => m.id === "gemini-4-neon")?.efforts).toEqual(["low", "medium", "high", "xhigh"]);
  // Antigravity's thinking_level option is recognized even without a thought_level category.
  expect(isEffortOption({ id: "thinking_level" })).toBe(true);
  expect(isEffortOption({ id: "thought_level" })).toBe(true);
});

test("automation setModel routes effort through thinking_level even without thought_level category", async () => {
  const { setModel } = await import("./automation");
  const calls: Array<{ method: string; params: Record<string, unknown> | undefined }> = [];
  const res = await setModel(
    {
      snapshot: () =>
        ({
          catalog: [
            {
              id: "antigravity",
              name: "Antigravity",
              models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon" }],
            },
          ],
          summary: {
            harness: "antigravity",
            configOptions: [{ id: "thinking_level", currentValue: "medium", options: [{ value: "high" }] }],
          },
        }) as never,
      call: async (method, params) => {
        calls.push({ method, params });
      },
      selectSession() {},
      openDiff() {},
    },
    "gemini-4-neon",
    "high",
  );
  expect(res).toEqual({ model: "gemini-4-neon", effort: "high" });
  expect(calls).toEqual([
    { method: "chat.model", params: { modelId: "gemini-4-neon" } },
    { method: "chat.effort", params: { configId: "thinking_level", value: "high" } },
  ]);
});
