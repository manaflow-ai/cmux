import { expect, test } from "bun:test";
import { cloudChatAsleep, cloudSleepingMachine } from "./cloudSleep";
import { cloudSendWakes, cloudTypingWakes, cloudWakeStillPaused, type CloudWakeState } from "./cloudWake";
import type { MachineLink } from "./machineLink";

// A Cloud chat started from New Tab sits in a workspace of this Mac: its page talks to this Mac's acpmux, which
// reaches the Cloud machine as a peer. So the page's own link is up even while the machine sleeps, and the chat
// had no handshake identity of its own. Only the app's link word for the chat's machine (machineLink.ts, from the
// chat's lane peer: SidebarBridge.paneMachine) says it sleeps. These are App.tsx's reads, in its order.
function wakeState(link: MachineLink | null, connected: boolean, chat = "chat-1"): CloudWakeState {
  const recovery = cloudChatAsleep({ link, recovery: undefined }) ? "paused" : undefined;
  return {
    cloud: cloudSleepingMachine(link) !== undefined,
    chat,
    linkUp: connected,
    paused: cloudWakeStillPaused(recovery, link, connected),
    unavailable: false,
  };
}

const paused: MachineLink = { machine: "vm_sleepy", link: "paused", words: "Paused" };
const connected: MachineLink = { machine: "vm_sleepy", link: "connected", words: "Connected" };

test("a paused Cloud chat on this Mac's acpmux: the send wakes the machine and waits, though the page's link is up", () => {
  const state = wakeState(paused, true);
  expect(cloudSleepingMachine(paused)).toBe("vm_sleepy");
  expect(cloudSendWakes(state)).toBe("chat-1");
});

test("typing in that chat wakes the machine once per sleep", () => {
  const state = { ...wakeState(paused, true), asleep: cloudChatAsleep({ link: paused, recovery: undefined }) };
  expect(cloudTypingWakes({ ...state, woke: undefined })).toBe("chat-1");
  expect(cloudTypingWakes({ ...state, woke: "chat-1" })).toBeUndefined();
});

test("once the machine is back the held prompt goes and a new send goes as usual", () => {
  expect(cloudWakeStillPaused("paused", connected, true)).toBe(false);
  expect(cloudSendWakes(wakeState(connected, true))).toBeUndefined();
});

test("with no link for the chat's machine nothing wakes: the app must name the machine (the bug's state)", () => {
  // Before SidebarBridge.paneMachine the app gave a Cloud chat in a local workspace no link at all.
  expect(cloudSendWakes(wakeState(null, true))).toBeUndefined();
});
