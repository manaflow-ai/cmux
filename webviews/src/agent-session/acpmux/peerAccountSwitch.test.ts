import { describe, expect, mock, test } from "bun:test";
import { CLOUD_V2_HARNESS } from "./cloudV2";
import { buildPeerChatAccounts, canShowQuickAccount, canSwitchPeerChatAccounts } from "./peerAccountSwitch";

describe("canSwitchPeerChatAccounts", () => {
  const base = {
    connected: true,
    healthLocal: false,
    origin: "local",
    sessionId: "sess-1",
    summary: { sessionId: "sess-1", peer: "leo-home", host: "leo-home", hostKind: "ssh", harness: "claude" },
    peerConnected: { "leo-home": true },
    daemonSupportsPeerAccountSwitch: true,
  };

  test("allows owner-connected SSH peer chats", () => {
    expect(canSwitchPeerChatAccounts(base)).toBe(true);
  });

  test("allows owner-connected Cloud V3 home chats", () => {
    expect(
      canSwitchPeerChatAccounts({
        ...base,
        summary: { sessionId: "sess-1", peer: "leo-home", host: "leo-home", hostKind: "cloud", harness: "claude" },
      }),
    ).toBe(true);
  });

  test("refuses Web guests and remote peer viewers", () => {
    expect(canSwitchPeerChatAccounts({ ...base, origin: "remote" })).toBe(false);
    expect(canSwitchPeerChatAccounts({ ...base, origin: "peer" })).toBe(false);
  });

  test("refuses Cloud V2 chats", () => {
    expect(
      canSwitchPeerChatAccounts({
        ...base,
        summary: { sessionId: "sess-1", host: "cloud-v2", hostKind: "cloud", harness: CLOUD_V2_HARNESS },
      }),
    ).toBe(false);
  });

  test("refuses local chats, unsent chats, offline peers, and daemons without peer-account-switch-v1", () => {
    expect(canSwitchPeerChatAccounts({ ...base, healthLocal: true })).toBe(false);
    expect(canSwitchPeerChatAccounts({ ...base, connected: false })).toBe(false);
    expect(canSwitchPeerChatAccounts({ ...base, sessionId: undefined })).toBe(false);
    expect(canSwitchPeerChatAccounts({ ...base, peerConnected: { "leo-home": false } })).toBe(false);
    expect(canSwitchPeerChatAccounts({ ...base, daemonSupportsPeerAccountSwitch: false })).toBe(false);
    expect(canSwitchPeerChatAccounts({ ...base, summary: { sessionId: "sess-1", harness: "claude" } })).toBe(false);
  });
});

describe("buildPeerChatAccounts", () => {
  test("omits local-only listFamily, setDefault, and logIn, while wiring scoped signIn and direct-subscription add", async () => {
    const routes = mock(async (_sessionId: string) => ({
      family: "claude",
      active: { routeId: "claude-work" },
      routes: [
        { id: "claude-work", name: "Work", kind: "direct-subscription", serves: true, enabled: true, signedIn: true },
      ],
    }));
    const set = mock(async (_sessionId: string, _routeId: string | null) => {});
    const minimal = buildPeerChatAccounts({ sessionId: () => "sess-1", routes, set });

    expect(minimal.listFamily).toBeUndefined();
    expect(minimal.setDefault).toBeUndefined();
    expect(minimal.add).toBeUndefined();
    expect(minimal.signIn).toBeUndefined();
    expect(minimal.logIn).toBeUndefined();

    const list = await minimal.list("sess-1");
    expect(routes).toHaveBeenCalledWith("sess-1");
    expect(list.family).toBe("claude");
    expect(list.active).toBe("claude-work");
    expect(list.accounts.map((a) => a.id)).toEqual(["claude-work"]);

    await minimal.set("sess-1", "claude-work");
    expect(set).toHaveBeenCalledWith("sess-1", "claude-work");

    const startCalls: unknown[][] = [];
    const finishCalls: unknown[][] = [];
    const openedOnMachine: string[] = [];
    const openedFallback: string[] = [];
    const addedPayloads: unknown[] = [];
    let refreshed = 0;

    const full = buildPeerChatAccounts({
      sessionId: () => "sess-1",
      routes,
      set,
      client: () => ({
        accountSignInStart: async (...args) => {
          startCalls.push(args);
          return {
            account: "codex-2",
            loginId: "login-codex",
            url: "https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback",
            autoUrl:
              "https://auth.openai.com/oauth/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback",
            callbackPort: 1455,
            needsCode: false,
            expiresAtMs: Date.now() + 60_000,
            added: true,
          };
        },
        accountSignInFinish: async (...args) => {
          finishCalls.push(args);
          return { signedIn: true, account: "codex-2" };
        },
        accountSignInCancel: async () => ({ cancelled: true }),
      }),
      openOnMachine: async (url) => {
        openedOnMachine.push(url);
        return true;
      },
      openURL: (url) => openedFallback.push(url),
      onSignedIn: () => {
        refreshed += 1;
      },
      canAdd: true,
      addOnPeer: async (account) => {
        addedPayloads.push(account);
      },
    });

    expect(full.listFamily).toBeUndefined();
    expect(full.setDefault).toBeUndefined();
    expect(full.logIn).toBeUndefined();
    expect(full.addSubscriptionOnly).toBe(true);

    const started = await full.signIn!.run({ action: "signInStart", family: "codex", name: "Work" });
    expect(started.ok).toBe(true);
    expect(startCalls).toEqual([["codex", "sess-1", "Work", "browser"]]);
    expect(openedOnMachine).toHaveLength(1);
    expect(openedFallback).toHaveLength(0);

    const finished = await full.signIn!.run({ action: "signInFinish", loginId: "login-codex" });
    expect(finished.ok).toBe(true);
    expect(finishCalls).toEqual([["login-codex", "sess-1", undefined]]);
    expect(refreshed).toBe(1);

    await full.add!({
      id: "claude-2",
      kind: "direct-subscription",
      family: "claude",
      name: "Work",
      accountHome: "~/.cmux/accounts/claude-2",
    });
    expect(addedPayloads).toEqual([
      {
        id: "claude-2",
        kind: "direct-subscription",
        family: "claude",
        name: "Work",
        accountHome: "~/.cmux/accounts/claude-2",
        sessionId: "sess-1",
      },
    ]);
    expect(refreshed).toBe(2);

    await expect(
      full.add!({ id: "key-1", kind: "direct-api-key", family: "claude", secret: "sk-ant-123" }),
    ).rejects.toThrow("peer.account_add_unsupported");
  });
});

describe("canShowQuickAccount", () => {
  const peerAccounts = buildPeerChatAccounts({
    sessionId: () => "sess-1",
    routes: async () => ({}),
    set: async () => {},
  });
  const localAccounts = { ...peerAccounts, listFamily: async () => ({ accounts: [] }) };

  test("shows for local chats and owner-connected peer / Cloud V3 chats with a session", () => {
    expect(
      canShowQuickAccount({
        menuAccountRow: true,
        chatAccounts: localAccounts,
        origin: "local",
        onCloud: false,
        summary: { harness: "claude" },
      }),
    ).toBe(true);
    expect(
      canShowQuickAccount({
        menuAccountRow: true,
        chatAccounts: peerAccounts,
        origin: "local",
        onCloud: true,
        summary: { sessionId: "sess-1", peer: "leo-home", host: "leo-home", hostKind: "cloud", harness: "claude" },
      }),
    ).toBe(true);
  });

  test("hides for unsent Cloud chats, Cloud V2 chats, Web guests, and non-owner peers", () => {
    expect(
      canShowQuickAccount({
        menuAccountRow: true,
        chatAccounts: localAccounts,
        origin: "local",
        onCloud: true,
        summary: { harness: "claude" },
      }),
    ).toBe(false);
    expect(
      canShowQuickAccount({
        menuAccountRow: true,
        chatAccounts: peerAccounts,
        origin: "local",
        onCloud: true,
        summary: { sessionId: "sess-1", host: "cloud-v2", hostKind: "cloud", harness: CLOUD_V2_HARNESS },
      }),
    ).toBe(false);
    expect(
      canShowQuickAccount({
        menuAccountRow: true,
        chatAccounts: peerAccounts,
        origin: "remote",
        onCloud: false,
        summary: { sessionId: "sess-1", peer: "leo-home", host: "leo-home", harness: "claude" },
      }),
    ).toBe(false);
    expect(
      canShowQuickAccount({
        menuAccountRow: true,
        chatAccounts: peerAccounts,
        origin: "peer",
        onCloud: false,
        summary: { sessionId: "sess-1", peer: "leo-home", host: "leo-home", harness: "claude" },
      }),
    ).toBe(false);
  });
});
