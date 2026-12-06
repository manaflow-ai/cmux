import { expect, test } from "bun:test";
import { translate } from "../i18n";
import type { MachineLink } from "../machineLink";
import {
  LIVE_LINK_DEADLINE_MS,
  liveLinkLine,
  liveLinkRetryWords,
  liveLinkShows,
  liveLinkWords,
  liveReconnectingWords,
  liveTurnDownCause,
  liveTurnLinkDown,
} from "./reconnectingLine";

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
  expect(words).toBe("Reconnecting to cmux on this Mac… the connection failed");
  expect(words).not.toContain("this-mac");
});

test("a chat on another machine says why it reconnects", () => {
  expect(liveTurnDownCause({ ...base, connection: "disconnected" })).toBe("linkLost");
  expect(liveTurnDownCause({ ...base, machineLink: { machine: "huge-blue", link: "offline", words: "Offline" } })).toBe(
    "linkLost",
  );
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

// cmux#74023: a Cloud chat said "Reconnecting to cloud-chats-11…" for hours while the app's link had
// ended for good (its machine's daemon crashed at each attach) and nothing redialed.
const cloud = (link: string, status?: string, extra: Partial<MachineLink> = {}): MachineLink => ({
  machine: "vm_1",
  link,
  words: "",
  ...(status ? { status } : {}),
  ...extra,
});
const down = { ...base, connection: "disconnected" };

test("a link the app ended says it cannot reach the machine, never that it reconnects", () => {
  for (const status of ["failed", "disconnected", "unreachable"]) {
    const line = liveLinkLine({ ...down, machineLink: cloud("offline", status, { detail: "parked_timeout" }) }, 0);
    expect(line).toEqual({ kind: "failed", detail: "parked_timeout" });
    expect(liveLinkWords(line!, "cloud-chats-11", translate)).toBe("Can't reach cloud-chats-11");
  }
  expect(liveLinkWords({ kind: "failed" }, undefined, translate)).toBe("Can't reach the machine");
});

test("a link on its way reconnects until the deadline, then says it cannot reach the machine", () => {
  const state = { ...down, machineLink: cloud("connecting", "reconnecting") };
  expect(liveLinkLine(state, 0)).toEqual({ kind: "reconnecting", cause: "linkLost" });
  expect(liveLinkLine(state, LIVE_LINK_DEADLINE_MS - 1)).toEqual({ kind: "reconnecting", cause: "linkLost" });
  expect(liveLinkLine(state, LIVE_LINK_DEADLINE_MS)).toEqual({ kind: "failed" });
  // An offline link the app still redials on its own (no ended status) is not ended at once either.
  expect(liveLinkLine({ ...down, machineLink: cloud("offline", "offline") }, 0)?.kind).toBe("reconnecting");
});

// A link the app ended is no person's to fix (the app connects it again itself, `retryAt`), so it waits out the
// shared bound as a link on its way does: one the app ends and connects again within it never shows. Past the
// bound the line says it cannot reach the machine and counts down to the app's own retry.
test("an ended link waits out the shared bound like a link on its way; a waking machine shows at once", () => {
  const ended = liveLinkLine({ ...down, machineLink: cloud("offline", "failed") }, 0);
  expect(ended?.kind).toBe("failed");
  expect(liveLinkShows(ended, false)).toBe(false);
  expect(liveLinkShows(ended, true)).toBe(true);
  expect(liveLinkShows({ kind: "reconnecting", cause: "linkLost" }, false)).toBe(false);
  expect(liveLinkShows({ kind: "reconnecting", cause: "linkLost" }, true)).toBe(true);
  expect(liveLinkShows({ kind: "waking" }, false)).toBe(true);
  expect(liveLinkShows(undefined, true)).toBe(false);
  expect(liveLinkRetryWords(25_400, translate)).toBe("Retrying in 25s");
  expect(liveLinkRetryWords(999, translate)).toBe("Retrying…");
});

test("an asleep machine says nothing at rest and that it wakes once a send woke it", () => {
  const asleep = { ...down, cloudAsleep: true, machineLink: cloud("paused", "pausedIdle") };
  expect(liveLinkLine(asleep, 0)).toBeUndefined();
  expect(liveLinkLine({ ...asleep, waking: true }, 0)).toEqual({ kind: "waking" });
  expect(liveLinkLine({ ...down, machineLink: cloud("connecting", "resuming") }, 0)).toEqual({ kind: "waking" });
  expect(liveLinkWords({ kind: "waking" }, "cloud-chats-11", translate)).toBe("cloud-chats-11 is asleep. Waking it…");
});

test("a chat on this Mac keeps its own reconnect words and never fails over to another machine's", () => {
  const line = liveLinkLine({ ...thisMac, linkDown: true }, LIVE_LINK_DEADLINE_MS);
  expect(line).toEqual({ kind: "reconnecting", cause: "thisMac" });
});
