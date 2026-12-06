// The unread-bar rules (unreadBar.ts): when each arm's bar draws and goes, where a chat opens, whether
// a return in place draws it, and the count Jump to latest shows for messages that arrive while the
// reader is up in the history. The store's own rules (unreadState.ts) run underneath, as the
// transcript drives them.
import { afterEach, describe, expect, test } from "bun:test";
import { type AcpmuxRow } from "../model";
import { type UnreadBarArm, unreadBarLook } from "./unreadBar.experiment";
import {
  arrivalsAfter,
  arrivalsMark,
  barShows,
  effectiveBanner,
  firstNewsAt,
  opensAtBar,
  readsAtOnce,
  realTime,
  setHostUnreadBar,
  unreadBarArm,
  unreadBarConfig,
} from "./unreadBar";
import {
  dissipateUnread,
  markUnreadRead,
  noteUnreadCount,
  noteUnreadMounted,
  noteUnreadNews,
  noteUnreadSide,
  readUnread,
  resetUnreadForTest,
  sinceDone,
} from "./unreadState";

const MARK = "chat:41";

afterEach(() => {
  resetUnreadForTest();
  setHostUnreadBar(undefined);
  globalThis.cmuxExperiments = undefined;
});

let n = 0;
const row = (kind: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => {
  n += 1;
  return { id: `${kind}-${n}`, kind, version: 1, at: n, ...fields };
};
const reply = (text = "Done.") => row("assistant", { text });
const ownPrompt = () => row("user", { text: "go on" });
const othersMessage = () => row("user", { text: "[a12] report", incoming: { kind: "message" } as AcpmuxRow["incoming"] });
const toolRun = () => row("tool", { text: "" });

describe("the arm in use", () => {
  test("the shipped default is the quiet line", () => {
    expect(unreadBarLook.defaultArm).toBe("quiet");
    expect(unreadBarArm()).toBe("quiet");
  });

  test("the app's Debug choice picks the arm, and a bad value falls back", () => {
    setHostUnreadBar("labeled");
    expect(unreadBarArm()).toBe("labeled");
    setHostUnreadBar("not-an-arm");
    expect(unreadBarArm()).toBe("quiet");
  });

  test("the gallery's override wins over the app's choice", () => {
    setHostUnreadBar("labeled");
    globalThis.cmuxExperiments = { [unreadBarLook.id]: "count" };
    expect(unreadBarArm()).toBe("count");
  });

  test("every arm has rules, and the same arm gives the same object", () => {
    for (const arm of Object.keys(unreadBarLook.arms) as (keyof typeof unreadBarLook.arms)[]) {
      expect(unreadBarConfig(arm).arm).toBe(arm);
      expect(unreadBarConfig(arm)).toBe(unreadBarConfig(arm));
    }
  });
});

describe("where a chat opens", () => {
  test("the quiet, labeled and pill arms open at the bar with the default banner setting (off)", () => {
    for (const arm of ["quiet", "labeled", "pill"] as const) expect(opensAtBar(unreadBarConfig(arm), "off")).toBe(true);
  });

  test("a banner the person turned on stays theirs on every arm: the chat opens at the latest message", () => {
    for (const arm of Object.keys(unreadBarLook.arms) as UnreadBarArm[]) {
      expect(effectiveBanner(unreadBarConfig(arm), "expanded")).toBe("expanded");
      expect(effectiveBanner(unreadBarConfig(arm), "collapsed")).toBe("collapsed");
      expect(opensAtBar(unreadBarConfig(arm), "expanded")).toBe(false);
    }
  });

  test("the count arm turns the default off into the expanded banner, and opens at the latest message", () => {
    const count = unreadBarConfig("count");
    expect(opensAtBar(count, "off")).toBe(false);
    expect(effectiveBanner(count, "off")).toBe("expanded");
  });

  test("today's arm keeps the person's banner setting", () => {
    const current = unreadBarConfig("current");
    expect(effectiveBanner(current, "collapsed")).toBe("collapsed");
    expect(opensAtBar(current, "off")).toBe(true);
    expect(opensAtBar(current, "expanded")).toBe(false);
  });
});

describe("a return to a chat left on screen (Chief's chat in Home)", () => {
  test("today's arm reads the bar at once; the new arms draw it", () => {
    expect(readsAtOnce(unreadBarConfig("current"), true)).toBe(true);
    for (const arm of ["quiet", "labeled", "count", "pill"] as const)
      expect(readsAtOnce(unreadBarConfig(arm), true)).toBe(false);
    // A chat picked or reshown is never read at once.
    expect(readsAtOnce(unreadBarConfig("current"), false)).toBe(false);
  });

  test("with the quiet arm the bar on screen at its first answer stays unread until it dwells", () => {
    const quiet = unreadBarConfig("quiet");
    noteUnreadMounted(MARK);
    noteUnreadNews(MARK, true);
    noteUnreadSide(MARK, "in", readsAtOnce(quiet, true));
    expect(barShows(quiet, MARK, readUnread())).toBe(true);
    dissipateUnread(MARK);
    expect(barShows(quiet, MARK, readUnread())).toBe(false);
  });

  test("with today's arm the same return never draws", () => {
    const current = unreadBarConfig("current");
    noteUnreadMounted(MARK);
    noteUnreadNews(MARK, true);
    noteUnreadSide(MARK, "in", readsAtOnce(current, true));
    expect(barShows(current, MARK, readUnread())).toBe(false);
  });
});

describe("when the bar goes", () => {
  test("a dwell arm goes once read: dwelt on, or seen and then the latest message reached", () => {
    const quiet = unreadBarConfig("quiet");
    noteUnreadMounted(MARK);
    noteUnreadNews(MARK, true);
    noteUnreadSide(MARK, "below");
    expect(barShows(quiet, MARK, readUnread())).toBe(true);
    noteUnreadSide(MARK, "in");
    expect(barShows(quiet, MARK, readUnread())).toBe(true);
    sinceDone(MARK, true);
    expect(barShows(quiet, MARK, readUnread())).toBe(false);
  });

  test("the labeled arm stays through the dwell and the latest message; only Mark read takes it", () => {
    const labeled = unreadBarConfig("labeled");
    noteUnreadMounted(MARK);
    noteUnreadNews(MARK, true);
    noteUnreadSide(MARK, "in");
    dissipateUnread(MARK);
    sinceDone(MARK, true);
    expect(barShows(labeled, MARK, readUnread())).toBe(true);
    markUnreadRead(MARK);
    expect(barShows(labeled, MARK, readUnread())).toBe(false);
  });

  test("no arm draws over nothing new (status lines, the person's own prompts)", () => {
    noteUnreadMounted(MARK);
    noteUnreadNews(MARK, false);
    for (const arm of Object.keys(unreadBarLook.arms) as (keyof typeof unreadBarLook.arms)[])
      expect(barShows(unreadBarConfig(arm), MARK, readUnread())).toBe(false);
  });

  test("another chat's mark says nothing about this bar", () => {
    noteUnreadMounted("chat:other");
    markUnreadRead("chat:other");
    expect(barShows(unreadBarConfig("quiet"), MARK, readUnread())).toBe(true);
  });

  test("the bar's count and its first time freeze once read, so its words never change as it fades", () => {
    noteUnreadMounted(MARK);
    noteUnreadCount(MARK, 3, 1_765_000_000_000);
    dissipateUnread(MARK);
    noteUnreadCount(MARK, 5, 1_765_000_999_000);
    expect(readUnread()?.count).toBe(3);
    expect(readUnread()?.firstAt).toBe(1_765_000_000_000);
  });

  test("a fixture's small time is no time to show", () => {
    expect(realTime(12)).toBeUndefined();
    expect(realTime(undefined)).toBeUndefined();
    expect(realTime(1_765_000_000_000)).toBe(1_765_000_000_000);
  });
});

describe("messages that arrive while the reader is up in the history", () => {
  test("counts what there is to read after the mark: replies and others' messages", () => {
    const mark = reply("Earlier.");
    const rows = [reply("Older."), mark, toolRun(), reply("One."), othersMessage(), toolRun(), reply("Two.")];
    expect(arrivalsAfter(rows, mark.id)).toBe(3);
  });

  test("never counts the person's own prompts, status rows or an empty reply", () => {
    const mark = reply();
    expect(arrivalsAfter([mark, ownPrompt(), toolRun(), reply("  ")], mark.id)).toBe(0);
  });

  test("zero at the mark itself, or with no mark", () => {
    const mark = reply();
    expect(arrivalsAfter([reply(), mark], mark.id)).toBe(0);
    expect(arrivalsAfter([reply(), mark], undefined)).toBe(0);
  });

  test("reads at most `reach` rows from the end, however long the chat grows", () => {
    const mark = reply();
    const rows = [mark, ...Array.from({ length: 50 }, () => reply())];
    expect(arrivalsAfter(rows, mark.id, 10)).toBe(10);
    expect(arrivalsAfter(rows, mark.id)).toBe(50);
  });

  test("a mark that left the rows (a live row replaced, a turn folded) counts nothing, not the whole reach", () => {
    expect(arrivalsAfter([reply(), reply(), reply()], "gone-row")).toBe(0);
  });

  test("the mark is the newest message to read, never a live or status row after it", () => {
    const last = reply("Latest.");
    expect(arrivalsMark([reply(), last, toolRun(), ownPrompt()])).toBe(last.id);
    expect(arrivalsMark([toolRun(), ownPrompt()])).toBeUndefined();
    expect(arrivalsMark([])).toBeUndefined();
  });

  test("older rows loaded above the view never change the count", () => {
    const mark = reply();
    const after = [reply(), reply()];
    const before = arrivalsAfter([mark, ...after], mark.id);
    expect(arrivalsAfter([reply("Loaded later."), reply("Older."), mark, ...after], mark.id)).toBe(before);
  });
});

describe("since when", () => {
  test("the bar's time is the first message to read under it, not the person's own prompt", () => {
    const line = row("sinceDivider");
    const prompt = row("user", { text: "go on", at: 1_765_000_000_000 });
    const first = row("assistant", { text: "Done.", at: 1_765_000_720_000 });
    const rows = [reply(), line, prompt, toolRun(), first, reply()];
    expect(firstNewsAt(rows, 1)).toBe(1_765_000_720_000);
  });

  test("no time without a line, without news, or with a fixture's small time", () => {
    expect(firstNewsAt([reply()], -1)).toBeUndefined();
    expect(firstNewsAt([row("sinceDivider"), ownPrompt()], 0)).toBeUndefined();
    expect(firstNewsAt([row("sinceDivider"), reply()], 0)).toBeUndefined();
  });

  test("a count update with no time clears the old time", () => {
    noteUnreadMounted(MARK);
    noteUnreadCount(MARK, 2, 1_765_000_000_000);
    noteUnreadCount(MARK, 2, undefined);
    expect(readUnread()?.firstAt).toBeUndefined();
  });
});
