import { expect, test } from "bun:test";
import type { ChatAccounts } from "./chatAccounts";
import { applySessionAccountPick } from "./quickModelMenuModel";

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
