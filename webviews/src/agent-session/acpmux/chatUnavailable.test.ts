import { expect, test } from "bun:test";
import { CONNECTING_GRACE_MS, chatUnavailable, offlineWhy } from "../../chat/transcript/chatUnavailable";

// Leo, 2026-10-29: "STOP SHOWING FUCKING BULLSHIT ON LOAD". A machine whose daemon announced its
// restart is still on its way up (acpmux reconnects at once): its chat is loading, which the pane
// shows as nothing, until the grace ends. Before, it was offline at once: a spinner and
// "Reconnecting…" on every remote daemon restart.
test("a machine whose daemon is restarting is loading within the grace, offline past it", () => {
  const peers = { box: { connected: false, state: "restarting", attempts: 0, lastSeen: 5 } };
  expect(chatUnavailable({ peer: "box", peers, waitedMs: 0 })).toEqual({ reason: "connecting", machine: "box" });
  expect(chatUnavailable({ peers, waitedMs: CONNECTING_GRACE_MS - 1 })).toEqual({
    reason: "connecting",
    machine: "box",
  });
  expect(chatUnavailable({ peer: "box", peers, waitedMs: CONNECTING_GRACE_MS })).toEqual({
    reason: "offline",
    machine: "box",
    lastSeen: 5,
  });
});

// Leo, 2026-11-28: "Keep chat/transcript state separate from cloud connectivity, and surface concrete
// failure reasons instead of a blank screen." Before, a Cloud machine acpmux knew was stopped (its
// `reason`, sent even while its link still reads `reconnecting`) read only as Offline.
test("an offline machine carries the concrete reason acpmux named for its link", () => {
  const peers = { vm: { connected: false, state: "reconnecting", attempts: 4, lastSeen: 5 } };
  const waitedMs = CONNECTING_GRACE_MS;
  expect(chatUnavailable({ peer: "vm", peers, waitedMs })).toEqual({ reason: "offline", machine: "vm", lastSeen: 5 });
  const stopped = { vm: { link: "reconnecting" as const, reason: "machine-stopped" as const } };
  expect(chatUnavailable({ peer: "vm", peers, waitedMs, links: stopped })).toEqual({
    reason: "offline",
    machine: "vm",
    lastSeen: 5,
    why: "machineStopped",
  });
  // The machine is not known: the one machine down still names its reason.
  expect(chatUnavailable({ peers, waitedMs, links: { vm: { link: "offline", reason: "disk-full" } } })).toEqual({
    reason: "offline",
    machine: "vm",
    lastSeen: 5,
    why: "diskFull",
  });
});

test("offlineWhy reads acpmux's reason, then a stuck link, then this Mac's network", () => {
  expect(offlineWhy(undefined)).toBeUndefined();
  expect(offlineWhy({ link: "offline" })).toBeUndefined();
  expect(offlineWhy({ link: "offline", cause: "peerDown" })).toBeUndefined();
  expect(offlineWhy({ link: "offline", reason: "credential-unavailable" })).toBe("credentialUnavailable");
  expect(offlineWhy({ link: "offline", reason: "login-needed" })).toBe("loginNeeded");
  expect(offlineWhy({ link: "offline", reason: "restart-budget-exceeded" })).toBe("restartBudgetExceeded");
  expect(offlineWhy({ link: "authFailed" })).toBe("authFailed");
  expect(offlineWhy({ link: "updateRequired" })).toBe("updateRequired");
  expect(offlineWhy({ link: "offline", cause: "localNetwork" })).toBe("localNetwork");
});
