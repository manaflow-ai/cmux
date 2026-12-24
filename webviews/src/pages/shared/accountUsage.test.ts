import { describe, expect, test } from "bun:test";
import {
  backAt,
  barTone,
  headroom,
  OLD_READING_MS,
  readAt,
  readingTime,
  rowWindows,
  switchTarget,
  timeLeft,
  usageCells,
  usageOut,
  usageTone,
} from "./accountUsage";

const now = 1_000_000;

describe("accountUsage", () => {
  test("headroom is the least room left, and a window past its reset is full again", () => {
    expect(headroom(undefined, now)).toBeUndefined();
    expect(
      headroom(
        [
          { id: "session", usedPercent: 35 },
          { id: "weekly", usedPercent: 90 },
        ],
        now,
      ),
    ).toBe(10);
    expect(headroom([{ id: "weekly", usedPercent: 100, resetsAt: now - 1 }], now)).toBe(100);
  });

  test("tone: ready, running low at 20% left, exhausted at none", () => {
    expect(usageTone([{ id: "session", usedPercent: 79 }], now)).toBe("ready");
    expect(usageTone([{ id: "session", usedPercent: 80 }], now)).toBe("low");
    expect(usageTone([{ id: "session", usedPercent: 100 }], now)).toBe("exhausted");
    expect(usageTone([], now)).toBeUndefined();
  });

  test("an exhausted account is back at the latest reset of its full windows", () => {
    const windows = [
      { id: "session", usedPercent: 100, resetsAt: now + 600 },
      { id: "weekly", usedPercent: 100, resetsAt: now + 7200 },
      { id: "other", usedPercent: 50, resetsAt: now + 99999 },
    ];
    expect(backAt(windows, now)).toBe(now + 7200);
    expect(backAt([{ id: "session", usedPercent: 100 }], now)).toBeUndefined();
  });

  test("bars turn amber at 80% used and red at 90%", () => {
    expect(barTone(79.9)).toBe("normal");
    expect(barTone(80)).toBe("warn");
    expect(barTone(90)).toBe("critical");
  });

  test("time left reads short", () => {
    expect(timeLeft(now - 5, now)).toBe("now");
    expect(timeLeft(now + 47 * 60, now)).toBe("47m");
    expect(timeLeft(now + (3 * 60 + 54) * 60, now)).toBe("3h 54m");
    expect(timeLeft(now + 2 * 3600, now)).toBe("2h");
    expect(timeLeft(now + (6 * 24 + 7) * 3600, now)).toBe("6d 7h");
  });

  test("a row draws the 5-hour window then the week, not a model's own limit", () => {
    const ids = rowWindows([
      { id: "weekly", usedPercent: 1 },
      { id: "weekly_fable", usedPercent: 2, group: "Fable" },
      { id: "session", usedPercent: 3 },
      { id: "weekly_3p", usedPercent: 4 },
    ]).map((window) => window.id);
    expect(ids).toEqual(["session", "weekly"]);
  });

  test("the switch target has the most room left, above 20%", () => {
    const others = [
      { item: "a", windows: [{ id: "session", usedPercent: 85 }] },
      { item: "b", windows: [{ id: "session", usedPercent: 40 }] },
      { item: "c", windows: [{ id: "session", usedPercent: 10 }] },
      { item: "d" },
    ];
    expect(switchTarget(others, now)).toBe("c");
    expect(switchTarget([others[0]!], now)).toBeUndefined();
  });
});

test("usageCells always shows the 5-hour and weekly bars, 0% for a window not reported", () => {
  expect(usageCells(undefined, now)).toEqual([]);
  expect(usageCells([{ id: "weekly_fable", usedPercent: 4 }], now)).toEqual([]);
  const weekOnly = usageCells([{ id: "weekly", usedPercent: 11.4, resetsAt: now + 3600 }], now);
  expect(weekOnly[0]).toEqual({ id: "session", used: 0, tone: "normal", out: false });
  expect(weekOnly[1]).toEqual({ id: "weekly", used: 11, tone: "normal", resetsAt: now + 3600, out: false });
  const both = usageCells(
    [
      { id: "weekly", usedPercent: 83, resetsAt: now + 7200 },
      { id: "session", usedPercent: 100, resetsAt: now + 600 },
    ],
    now,
  );
  expect(both.map((cell) => [cell?.id, cell?.used, cell?.tone, cell?.out])).toEqual([
    ["session", 100, "critical", true],
    ["weekly", 83, "warn", false],
  ]);
  // A window whose reset passed is empty again, with no reset to show.
  expect(usageCells([{ id: "session", usedPercent: 100, resetsAt: now - 1 }], now)[0]).toEqual({
    id: "session",
    used: 0,
    tone: "normal",
    out: false,
  });
});

describe("usageOut", () => {
  const nowMs = 1_800_000_000_000;
  test("a full 5-hour or weekly window marks the account out", () => {
    expect(
      usageOut(
        {
          windows: [
            { id: "session", usedPercent: 100 },
            { id: "weekly", usedPercent: 40 },
          ],
        },
        nowMs,
      ),
    ).toBe(true);
    expect(usageOut({ windows: [{ id: "weekly", usedPercent: 100 }] }, nowMs)).toBe(true);
  });
  test("a full model limit or group quota leaves the account open", () => {
    const windows = [
      { id: "session", usedPercent: 20 },
      { id: "weekly", usedPercent: 40 },
      { id: "weekly_opus", usedPercent: 100 },
      { id: "claude-gpt", usedPercent: 100, group: "Claude and GPT models" },
    ];
    expect(usageOut({ windows }, nowMs)).toBe(false);
  });
});

describe("reading time", () => {
  test("a reading's time: only a real one, the time of day today, the day too before today", () => {
    expect(readAt(undefined)).toBeUndefined();
    expect(readAt({ readAt: 0 })).toBeUndefined();
    expect(readAt({ readAt: "10:42" })).toBeUndefined();
    expect(readAt({ readAt: 1_797_000_000_000 })).toBe(1_797_000_000_000);
    const at = new Date(2026, 11, 21, 10, 42).getTime();
    expect(readingTime(at, at + OLD_READING_MS, "en-US")).toMatch(/^10:42\sAM$/);
    expect(readingTime(at, at + 3 * 86_400_000, "en-US")).toMatch(/^Dec 21, 10:42\sAM$/);
  });
});
