// Offline and degraded, end to end in the pane's own models (lifecycle-flows-audit part 9).
// Leo, 2026-11-30: "there's prob a lot more lifecycle flows we need to audit and just have down
// pat for everybody". The acpmux side of each flow is cmux-tui/crates/acpmux/tests/offline_journey.rs
// (and carrier_faults.rs, rc_faults.rs); this file pins what the person sees at each step of the
// same three flows: the daemon killed mid-turn and back, a 3 s carrier blip, and a full disk.
import { expect, test } from "bun:test";
import { CONNECTING_GRACE_MS, chatUnavailable } from "./chatUnavailable";
import { offlineWhyWordsKey } from "./composerStatusModel";
import { failureCopy, failureKind, failureRecovery } from "./failureCopy";
import { PEER_LINK_DEADLINE_MS } from "./hostLine";
import { HOST_ERROR_DEADLINE_MS, hostErrorShows, hostRecoveryLine, hostSelfRetrying } from "./hostRetry";
import { translatorFor } from "./i18n";

const t = translatorFor("en");

// Flow 1: the daemon is killed (SIGKILL) in the middle of a turn. The pane's handshake fails with
// a lost transport until the next daemon answers (the CLI or the app starts it; offline_journey.rs
// bounds that at 10 s). Nothing is said for HOST_ERROR_DEADLINE_MS: a restart ends well inside it.
test("a daemon killed mid-turn says nothing while the next one starts, and nothing once it answers", () => {
  const lost = { code: "native.not_connected" };
  for (const failingForMs of [0, 3_000, 10_000, HOST_ERROR_DEADLINE_MS - 1]) {
    expect(hostErrorShows(lost, failingForMs)).toBe(false);
    // The line draws nothing while the pane retries by itself (HostError.tsx HostUnavailableLine).
    expect(hostSelfRetrying(lost, false, failingForMs)).toBe(true);
  }
  // A dropped socket alone is no down link: no chip. Only a connect that failed for real is.
  expect(hostRecoveryLine({ linkDown: false, now: 0 })).toBeUndefined();
  expect(hostRecoveryLine({ linkDown: true, now: 0 })).toEqual({ kind: "reconnecting" });
  // The restarted daemon restoring its chats says so, with the time waited.
  expect(hostRecoveryLine({ linkDown: true, restoring: { waitedMs: 1_000, at: 0 }, now: 2_000 })).toEqual({
    kind: "restoring",
    waitedMs: 3_000,
  });
  // The new daemon answers: the connect clears the down link and the chip goes.
  expect(hostRecoveryLine({ linkDown: undefined, now: 5_000 })).toBeUndefined();
  // Past the deadline the failure is said, but the pane still asks again by itself: no Retry.
  expect(hostErrorShows(lost, HOST_ERROR_DEADLINE_MS)).toBe(true);
  expect(hostSelfRetrying(lost, false, HOST_ERROR_DEADLINE_MS)).toBe(true);
});

// Flow 2: the carrier to the chat's machine drops for 3 s. acpmux answers a send in the gap with
// `peer_disconnected` or `peer_unreachable` while it redials (carrier_faults.rs). Nothing shows:
// not at 3 s, not at 10 s, not until the machine has been unreachable PEER_LINK_DEADLINE_MS.
test("a 3 s carrier blip shows no line and no offline state, and the chat comes back by itself", () => {
  for (const state of ["degraded", "reconnecting", "restarting"]) {
    const gap = { reason: "peer_disconnected", data: { peer: "box", peerState: state } };
    for (const failingForMs of [0, 3_000, 10_000]) expect(hostErrorShows(gap, failingForMs)).toBe(false);
  }
  const unreachable = { message: "peer_unreachable: box (reconnecting, last seen 3s ago)" };
  expect(hostErrorShows(unreachable, 3_000)).toBe(false);
  expect(hostSelfRetrying(unreachable, false, 3_000)).toBe(true);
  // A machine gone for real is said only once the person can act on it.
  expect(hostErrorShows(unreachable, PEER_LINK_DEADLINE_MS - 1)).toBe(false);
  expect(hostErrorShows(unreachable, PEER_LINK_DEADLINE_MS)).toBe(true);
  // The chat's own state: reconnecting inside the grace is loading (nothing drawn), and the
  // reconnect lists the chat again.
  const blip = { box: { connected: false, state: "reconnecting", attempts: 0, lastSeen: 5 } };
  expect(chatUnavailable({ peer: "box", peers: blip, waitedMs: 3_000 })).toEqual({
    reason: "connecting",
    machine: "box",
  });
  expect(3_000).toBeLessThan(CONNECTING_GRACE_MS);
});

// Flow 3: a full disk. On this Mac the daemon's store refuses the turn's entries (`disk.full`);
// a turn still refused once BROKEN_ANSWER_BOUND passes fails with that reason (acpmux
// hub/permissions/inbound.rs), and its card names the full disk and says to free space. On the
// chat's machine, acpmux names the link's reason (`OfflineReason::DiskFull`, linkState "disk-full").
test("a full disk is named with what to do, and goes once space returns", () => {
  for (const [message, code] of [
    ["no space left on device (os error 28)", undefined],
    ["the store refused the entry", "disk.full"],
    ["disk quota exceeded", undefined],
  ] as const) {
    expect(failureKind(message, undefined, code)).toBe("disk-full");
  }
  expect(failureRecovery("disk-full")).toBe("retry");
  const copy = failureCopy(t, "no space left on device (os error 28)");
  expect(copy).toContain("disk is full");
  expect(copy).toContain("Free up some space");
  // acpmux's own words stay out of the card.
  expect(copy).not.toMatch(/ENOSPC|os error|disk\.full/);

  // The chat's machine is down because its disk is full: the state names it.
  const peers = { vm: { connected: false, state: "reconnecting", attempts: 4, lastSeen: 5 } };
  const links = { vm: { link: "offline" as const, reason: "disk-full" as const } };
  const full = chatUnavailable({ peer: "vm", peers, waitedMs: CONNECTING_GRACE_MS, links });
  expect(full).toEqual({ reason: "offline", machine: "vm", lastSeen: 5, why: "diskFull" });
  expect(t(offlineWhyWordsKey("diskFull"), { subject: "vm" })).toBe("vm's disk is full");
  // Space freed: the machine reconnects and acpmux drops the reason, so nothing says the disk is
  // full any more (a chat it lists again draws no unavailable state at all).
  const back = { vm: { connected: true, state: "connected", attempts: 0, lastSeen: 9 } };
  const after = chatUnavailable({ peer: "vm", peers: back, waitedMs: CONNECTING_GRACE_MS, links: {} });
  expect(after.reason).not.toBe("offline");
  expect("why" in after).toBe(false);
});
