import { expect, test } from "bun:test";
import { liveTurnLinkDown } from "./reconnectingLine";

const base = {
  cloudAsleep: false,
  linkDown: false,
  connection: "connected",
  sessionId: "sess-1",
  chatAttached: true,
  isWorking: true,
  tailMidTurn: false,
  daemonWaitingSince: undefined,
  machineLink: null,
};

test("live attached working chat is not marked down", () => {
  expect(liveTurnLinkDown(base)).toBe(false);
});

test("kept mid-turn tail awaiting attach is marked down", () => {
  expect(liveTurnLinkDown({ ...base, chatAttached: undefined, isWorking: false, tailMidTurn: true })).toBe(true);
});

test("disconnected or connecting wire is marked down", () => {
  expect(liveTurnLinkDown({ ...base, connection: "disconnected" })).toBe(true);
  expect(liveTurnLinkDown({ ...base, connection: "connecting: failed" })).toBe(true);
  expect(liveTurnLinkDown({ ...base, connection: "failed" })).toBe(true);
  expect(liveTurnLinkDown({ ...base, linkDown: true })).toBe(true);
});

test("unresponsive daemon request (daemonWaitingSince) is marked down", () => {
  expect(liveTurnLinkDown({ ...base, daemonWaitingSince: 1_000 })).toBe(true);
});

test("carrier supervisor reporting reconnecting or offline is marked down", () => {
  expect(
    liveTurnLinkDown({
      ...base,
      machineLink: { machine: "cloud-chats-5", link: "reconnecting", words: "Reconnecting" },
    }),
  ).toBe(true);
  expect(
    liveTurnLinkDown({
      ...base,
      machineLink: { machine: "cloud-chats-5", link: "offline", words: "Offline" },
    }),
  ).toBe(true);
  expect(
    liveTurnLinkDown({
      ...base,
      machineLink: { machine: "cloud-chats-5", link: "connected", words: "Connected" },
    }),
  ).toBe(false);
});

test("paused Cloud machine at rest suppresses reconnecting state", () => {
  expect(
    liveTurnLinkDown({
      ...base,
      cloudAsleep: true,
      connection: "disconnected",
      chatAttached: undefined,
      tailMidTurn: true,
    }),
  ).toBe(false);
});
