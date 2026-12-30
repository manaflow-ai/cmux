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
  });
});

describe("buildPeerChatAccounts", () => {
  test("scopes remote chat accounts to list and set only (never local defaults or add)", async () => {
    const routes = mock(async (_sessionId: string) => ({
      family: "claude",
      active: { routeId: "claude-work", scope: "chat" },
      routes: [
        { id: "claude-work", name: "Work", kind: "direct-subscription", serves: true, enabled: true, signedIn: true },
        { id: "claude-home", name: "Home", kind: "direct-subscription", serves: true, enabled: true, signedIn: true },
      ],
    }));
    const set = mock(async (_sessionId: string, _routeId: string | null) => undefined);

    const accounts = buildPeerChatAccounts({ routes, set });
    expect(accounts.listFamily).toBeUndefined();
    expect(accounts.setDefault).toBeUndefined();
    expect(accounts.add).toBeUndefined();
    expect(accounts.signIn).toBeUndefined();
    expect(accounts.logIn).toBeUndefined();

    const listed = await accounts.list("sess-1");
    expect(routes).toHaveBeenCalledWith("sess-1");
    expect(listed.active).toBe("claude-work");
    expect(listed.accounts.map((a) => a.id)).toEqual(["claude-work", "claude-home"]);

    await accounts.set("sess-1", "claude-home");
    expect(set).toHaveBeenCalledWith("sess-1", "claude-home");
  });
});

describe("canShowQuickAccount", () => {
  const peerAccounts = buildPeerChatAccounts({
    routes: async () => ({ routes: [] }),
    set: async () => undefined,
  });
  const localAccounts = {
    ...peerAccounts,
    listFamily: async () => ({ accounts: [] }),
  };

  test("shows for local fresh and started chats", () => {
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
        chatAccounts: localAccounts,
        origin: "local",
        onCloud: false,
        summary: { sessionId: "local-1", harness: "claude" },
      }),
    ).toBe(true);
  });

  test("shows for started owner-connected peer / Cloud V3 chats", () => {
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
