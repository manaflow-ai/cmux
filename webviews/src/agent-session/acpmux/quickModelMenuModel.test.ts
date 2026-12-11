import { expect, test } from "bun:test";
import type { ChatAccounts } from "./chatAccounts";
import { AcpmuxRpcError } from "./handoff/protocol";
import { accountSwitchReason, applyFamilyAccountPick, applySessionAccountPick } from "./quickModelMenuModel";

function accounts(active: string | undefined, refuse: unknown = new Error("route.unavailable")): ChatAccounts {
  return {
    list: async () => ({ accounts: [], family: "codex", ...(active ? { active, scope: "family" } : {}) }),
    set: async () => {
      if (refuse) throw refuse;
    },
    setDefault: async () => {
      if (refuse) throw refuse;
    },
  };
}

async function quietly<T>(run: () => Promise<T>): Promise<{ value: T; warned: unknown[][] }> {
  const warn = console.warn;
  const warned: unknown[][] = [];
  console.warn = (...args: unknown[]) => void warned.push(args);
  try {
    return { value: await run(), warned };
  } finally {
    console.warn = warn;
  }
}

// acpmux refuses a ChatGPT plan for a chat whose harness is not a Codex app-server (routes.rs
// `check_local_harness`): the words it answered with.
const appServerRequired = () =>
  new AcpmuxRpcError({
    code: -32602,
    message: "ChatGPT connections require a codex app-server harness.",
    data: { reason: "chatgpt.app_server_required" },
  });

// A Codex account signed in from the picker becomes the family default (acpmux account_sign_in.rs):
// a refused chat switch onto that same account is no failure, so no "Couldn't switch account".
test("a refused switch onto the account the chat already runs on is not a failure", async () => {
  const { value } = await quietly(async () => [
    await applySessionAccountPick(accounts("codex-3"), "chat-1", "codex-3", "codex"),
    await applySessionAccountPick(accounts("codex-login"), "chat-1", "codex-3", "codex"),
    await applySessionAccountPick(accounts(undefined), "chat-1", null, "codex"),
  ]);
  expect(value.map((pick) => pick.ok)).toEqual([true, false, false]);
  expect((await applySessionAccountPick(accounts(undefined, false), "chat-1", "codex-3", "codex")).ok).toBe(true);
});

// The picker read only "Couldn't switch account" for a refused Codex switch (2026-12-11), its cause
// nowhere: the refusal's own words come back with it and go to the log.
test("a refused chat switch carries acpmux's reason and logs it", async () => {
  const { value, warned } = await quietly(() =>
    applySessionAccountPick(accounts("codex-login", appServerRequired()), "chat-1", "chatgpt", "codex"),
  );
  expect(value).toEqual({ ok: false, reason: "ChatGPT connections require a codex app-server harness." });
  expect(warned).toHaveLength(1);
  expect(warned[0]?.[1]).toMatchObject({
    sessionId: "chat-1",
    routeId: "chatgpt",
    family: "codex",
    code: "chatgpt.app_server_required",
    reason: "ChatGPT connections require a codex app-server harness.",
  });
});

test("a refused family default carries its reason and logs it", async () => {
  const { value, warned } = await quietly(() =>
    applyFamilyAccountPick(accounts(undefined, appServerRequired()), "codex", "chatgpt"),
  );
  expect(value).toEqual({ ok: false, reason: "ChatGPT connections require a codex app-server harness." });
  expect(warned[0]?.[1]).toMatchObject({ family: "codex", routeId: "chatgpt", code: "chatgpt.app_server_required" });
  expect((await applyFamilyAccountPick(accounts(undefined, false), "codex", "chatgpt")).ok).toBe(true);
});

test("a refusal that says nothing shows the note alone", async () => {
  expect(accountSwitchReason(new Error(""))).toBeUndefined();
  expect(accountSwitchReason(undefined)).toBeUndefined();
  const { value } = await quietly(() => applySessionAccountPick(accounts(undefined, {}), "chat-1", "chatgpt", "codex"));
  expect(value).toEqual({ ok: false });
});
