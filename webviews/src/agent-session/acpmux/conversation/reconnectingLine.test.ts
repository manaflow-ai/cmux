import { expect, test } from "bun:test";
import { translate } from "../i18n";
import { liveReconnectingWords, liveTurnDownCause, liveTurnLinkDown } from "./reconnectingLine";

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

// Leo, 2026-12-04, in his NIGHTLY: "idk why Reconnecting to [this Mac]... is appearing". The chat
// ran on this Mac's own acpmux, alive but busy: a slow attach or a late reply said "Reconnecting to
// <this Mac's name>…".
const thisMac = { ...base, onThisMac: true };

test("a chat on this Mac never reconnects while its acpmux is up, however slow", () => {
  expect(liveTurnDownCause({ ...thisMac, chatAttached: undefined, tailMidTurn: true })).toBeUndefined();
  expect(liveTurnDownCause({ ...thisMac, chatAttached: false, isWorking: true })).toBeUndefined();
  expect(liveTurnDownCause({ ...thisMac, daemonWaitingSince: 1_000 })).toBeUndefined();
  expect(liveTurnDownCause({ ...thisMac, connection: "connecting: handshake" })).toBeUndefined();
  expect(liveTurnDownCause({ ...thisMac, connection: "disconnected" })).toBeUndefined();
  expect(
    liveTurnDownCause({ ...thisMac, machineLink: { machine: "this-mac", link: "reconnecting", words: "" } }),
  ).toBeUndefined();
});

test("a chat on this Mac reconnects only when a connect to its acpmux failed, and says so", () => {
  expect(liveTurnDownCause({ ...thisMac, linkDown: true })).toBe("thisMac");
  const words = liveReconnectingWords("thisMac", "this-mac", translate);
  expect(words).toBe("Reconnecting to acpmux on this Mac… the connection failed");
  expect(words).not.toContain("this-mac");
});

test("a chat on another machine says why it reconnects", () => {
  expect(liveTurnDownCause({ ...base, connection: "disconnected" })).toBe("linkLost");
  expect(
    liveTurnDownCause({ ...base, machineLink: { machine: "huge-blue", link: "offline", words: "Offline" } }),
  ).toBe("linkLost");
  expect(liveTurnDownCause({ ...base, daemonWaitingSince: 1_000 })).toBe("notAnswering");
  expect(liveTurnDownCause({ ...base, chatAttached: undefined, tailMidTurn: true })).toBe("notAttached");
  expect(liveReconnectingWords("linkLost", "huge-blue", translate)).toBe(
    "Reconnecting to huge-blue… the connection dropped",
  );
  expect(liveReconnectingWords("notAnswering", "huge-blue", translate)).toBe(
    "Reconnecting to huge-blue… it is not answering",
  );
  expect(liveReconnectingWords("notAttached", "huge-blue", translate)).toBe(
    "Reconnecting to huge-blue… the chat is not attached yet",
  );
});
