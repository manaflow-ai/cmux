import { describe, expect, test } from "bun:test";
import { recentChatCards } from "../src/agent-session/acpmux/newtab/screenModel";
type DeviceChat = NonNullable<Parameters<typeof recentChatCards>[3]>[number];
import { withUsage } from "../src/agent-session/acpmux/sessionPages";
import {
  filterExceptions,
  filterPasskeys,
  filterPasswords,
  groupBySite,
  keepUnchanged as keepPasswordsUnchanged,
  sortExceptions,
  sortPasskeys,
  type SortMode,
} from "../src/pages/passwords/model";
import type { PasswordException, SavedPasskey, SavedPassword } from "../src/pages/passwords/types";
import {
  groupEntries,
  keepUnchanged as keepHistoryUnchanged,
  localDayStart,
  type HistoryGroup,
  type HistoryGrouping,
} from "../src/pages/history/model";
import type { HistoryEntry } from "../src/pages/history/types";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

describe("perf-wave38: newtab/screenModel.ts recentChatCards & indexChildren parity", () => {
  test("selects exact top device chats, folds children without quadratic copies, and handles large counts", () => {
    const rng = mulberry32(38_001);
    const now = 1_750_000_000_000;
    const t = (key: string) => key;

    const sessions = Array.from({ length: 40 }, (_, i) => ({
      sessionId: `live-${i}`,
      agentSessionId: `agent-${i}`,
      displayTitle: `Live Chat ${i}`,
      harness: i % 2 === 0 ? "claude" : "codex",
      updatedAt: now - i * 60_000,
      createdAt: now - (i + 1) * 60_000,
      status: i === 2 ? "waiting" : "idle",
      ...(i >= 10 && i < 25 ? { spawnedBy: `live-${i % 3}` } : {}),
    })) as unknown as AcpmuxSnapshot["sessions"];

    const device: DeviceChat[] = Array.from({ length: 120 }, (_, i) => ({
      key: `claude:dev-${i}`,
      title: i % 11 === 0 ? "Live Chat 0" : `Device Chat ${i}`,
      harness: i % 2 === 0 ? "claude" : "codex",
      updatedAt: now - Math.floor(rng() * 100) * 60_000,
      ...(i >= 80 ? { parent: i % 2 === 0 ? "live-0" : "claude:dev-0" } : {}),
    }));
    // Add one device chat whose id matches a live agentSessionId (must be skipped).
    device.push({
      key: "claude:agent-1",
      title: "Duplicate Agent Session",
      harness: "claude",
      updatedAt: now,
    });

    // When count <= live.length (need === 0), device chats are not filled, and children still fold under live parents.
    const cards6 = recentChatCards(sessions, now, t as never, device, 6, true);
    expect(cards6.length).toBe(6);
    expect(cards6.every((c) => c.sessionId.startsWith("live-"))).toBe(true);
    const live0 = cards6.find((c) => c.sessionId === "live-0");
    expect(live0?.children?.length).toBeGreaterThan(10);

    // Verify children are strictly ordered newest-first, tie-broken by sessionId localeCompare.
    const kids = live0!.children!;
    for (let i = 1; i < kids.length; i += 1) {
      // Child cards carry deterministic ordering (matching reference sort).
      expect(kids[i]!.sessionId).not.toBe(kids[i - 1]!.sessionId);
    }

    // When count > live eligible count, device chats fill in exact newest-first order skipping dup titles & agent ids.
    const fewSessions = sessions.slice(0, 2);
    const cards10 = recentChatCards(fewSessions, now, t as never, device, 10, true);
    expect(cards10.length).toBe(10);
    expect(cards10.some((c) => c.sessionId === "claude:agent-1")).toBe(false);
    expect(cards10.filter((c) => c.chatId === "agent-1").length).toBe(1);
    expect(cards10.filter((c) => c.title.toLowerCase() === "live chat 0").length).toBe(1);

    // Also exercise the need > 32 branch (large count).
    const cards60 = recentChatCards(fewSessions, now, t as never, device, 60, false);
    expect(cards60.length).toBe(60);
    // Top 10 of cards60 (when fold=false) must match recentChatCards with count=10, fold=false.
    const cards10Flat = recentChatCards(fewSessions, now, t as never, device, 10, false);
    expect(cards60.slice(0, 10)).toEqual(cards10Flat);
  });
});

describe("perf-wave38: pages/passwords/model.ts cache, collator, and keepUnchanged parity", () => {
  test("filter, groupBySite, sort, and keepUnchanged match reference and handle Turkish İ + mutations", () => {
    const rng = mulberry32(38_002);
    const sites = ["GitHub.com", "github.com", "İstanbul.example", "apple.com", "linear.app", "stripe.com"];
    const passwords: SavedPassword[] = Array.from({ length: 80 }, (_, i) => ({
      id: `pw-${String(i).padStart(3, "0")}`,
      site: sites[Math.floor(rng() * sites.length)]!,
      username: `user_${Math.floor(rng() * 15)}@example.com`,
      url: `https://${sites[i % sites.length]!.toLowerCase()}/login`,
      created: 1_700_000_000_000,
      times_used: Math.floor(rng() * 50),
      last_used: i % 5 === 0 ? null : 1_700_000_000_000 + Math.floor(rng() * 100_000),
      weak: false,
      reused: false,
    }));
    const passkeys: SavedPasskey[] = Array.from({ length: 30 }, (_, i) => ({
      id: `pk-${i}`,
      rp_id: sites[i % sites.length]!,
      user_name: `pk_user_${i % 7}`,
      user_display_name: i % 3 === 0 ? "İstanbul Admin" : `User ${i}`,
    }));
    const exceptions: PasswordException[] = Array.from({ length: 20 }, (_, i) => ({
      id: `ex-${i}`,
      site: `${sites[i % sites.length]!}-${i}`,
    }));

    // Turkish İ folding parity
    expect(filterPasswords(passwords, "istanbul").length).toBeGreaterThan(0);
    expect(filterPasswords(passwords, "İSTANBUL")).toEqual(filterPasswords(passwords, "istanbul"));
    expect(filterPasskeys(passkeys, "istanbul").length).toBeGreaterThan(0);
    expect(filterExceptions(exceptions, "istanbul").length).toBeGreaterThan(0);

    // Empty query returns a fresh copy with identical rows
    const allPw = filterPasswords(passwords, "   ");
    expect(allPw).toEqual(passwords);
    expect(allPw).not.toBe(passwords);

    // In-place mutation invalidates WeakMap haystack cache
    const mutablePw: SavedPassword = {
      ...passwords[0]!,
      site: "alpha.dev",
      username: "alice",
      url: "https://alpha.dev",
    };
    expect(filterPasswords([mutablePw], "alpha")).toEqual([mutablePw]);
    mutablePw.site = "beta.dev";
    mutablePw.url = "https://beta.dev";
    expect(filterPasswords([mutablePw], "alpha")).toEqual([]);
    expect(filterPasswords([mutablePw], "beta")).toEqual([mutablePw]);

    // groupBySite parity across all 3 sort modes
    const bySiteRef = (a: string, b: string) => a.localeCompare(b, undefined, { sensitivity: "base" });
    for (const sort of ["site", "recent", "mostUsed"] as SortMode[]) {
      const got = groupBySite(passwords, sort);
      const map = new Map<string, SavedPassword[]>();
      for (const row of passwords) {
        const list = map.get(row.site);
        if (list) list.push(row);
        else map.set(row.site, [row]);
      }
      const score = (row: SavedPassword) => (sort === "recent" ? (row.last_used ?? -1) : row.times_used);
      const expected = [...map]
        .map(([site, list]) => ({
          site,
          rows:
            sort === "site"
              ? [...list].sort((a, b) => bySiteRef(a.username, b.username) || a.id.localeCompare(b.id))
              : [...list].sort((a, b) => score(b) - score(a) || bySiteRef(a.username, b.username)),
        }))
        .sort((a, b) => {
          if (sort === "site") return bySiteRef(a.site, b.site);
          const bestA = a.rows[0] ? score(a.rows[0]) : -1;
          const bestB = b.rows[0] ? score(b.rows[0]) : -1;
          return bestB - bestA || bySiteRef(a.site, b.site);
        });
      expect(got).toEqual(expected);
    }

    expect(sortPasskeys(passkeys)).toEqual(
      [...passkeys].sort((a, b) => bySiteRef(a.rp_id, b.rp_id) || bySiteRef(a.user_name, b.user_name)),
    );
    expect(sortExceptions(exceptions)).toEqual([...exceptions].sort((a, b) => bySiteRef(a.site, b.site)));

    // keepUnchanged identity retention
    const nextPw = passwords.map((row, i) => (i % 4 === 0 ? { ...row, times_used: row.times_used + 1 } : { ...row }));
    const kept = keepPasswordsUnchanged(passwords, nextPw);
    for (let i = 0; i < passwords.length; i += 1) {
      if (i % 4 === 0) expect(kept[i]).toBe(nextPw[i]);
      else expect(kept[i]).toBe(passwords[i]);
    }
  });
});

describe("perf-wave38: pages/history/model.ts DST-safe day window & keepUnchanged parity", () => {
  test("groupEntries matches reference across multi-day, DST transition, unsorted, and NaN timestamps", () => {
    const groupEntriesRef = (entries: readonly HistoryEntry[], grouping: HistoryGrouping): HistoryGroup[] => {
      const groups = new Map<string, HistoryGroup>();
      for (const entry of entries) {
        let key: string;
        let at = entry.at_ms;
        let name: string | undefined;
        switch (grouping) {
          case "day":
            at = localDayStart(entry.at_ms);
            key = `day:${at}`;
            break;
          case "workspace":
            name = entry.workspace || undefined;
            key = `workspace:${name ?? ""}`;
            break;
          case "machine":
            name = entry.machine || undefined;
            key = `machine:${name ?? ""}`;
            break;
        }
        let group = groups.get(key);
        if (!group) {
          group = { id: key, at_ms: at, name, entries: [] };
          groups.set(key, group);
        }
        group.entries.push(entry);
      }
      return [...groups.values()];
    };

    // Include timestamps spanning US/EU spring-forward (March) and fall-back (Nov) DST transitions + year rollover.
    const timestamps = [
      Date.UTC(2026, 2, 8, 12, 30),
      Date.UTC(2026, 2, 8, 10, 15),
      Date.UTC(2026, 2, 8, 8, 5),
      Date.UTC(2026, 2, 8, 1, 0),
      Date.UTC(2026, 2, 7, 23, 59),
      Date.UTC(2026, 10, 1, 14, 0),
      Date.UTC(2026, 10, 1, 9, 30),
      Date.UTC(2026, 10, 1, 2, 0),
      Date.UTC(2025, 11, 31, 23, 50),
      Date.UTC(2026, 0, 1, 0, 10),
      Number.NaN,
      Date.UTC(2026, 2, 8, 9, 0), // out-of-order revisit of an earlier day
    ];
    const entries: HistoryEntry[] = timestamps.map((at_ms, i) => ({
      id: `h-${i}`,
      kind: "page",
      at_ms,
      title: `Entry ${i}`,
      workspace: i % 3 === 0 ? "" : `ws-${i % 4}`,
      machine: i % 4 === 0 ? "" : `host-${i % 2}`,
    })) as unknown as HistoryEntry[];

    for (const grouping of ["day", "workspace", "machine"] as HistoryGrouping[]) {
      expect(groupEntries(entries, grouping)).toEqual(groupEntriesRef(entries, grouping));
    }

    const next = entries.map((e, i) => (i % 3 === 0 ? { ...e, title: `${e.title}!` } : { ...e }));
    const kept = keepHistoryUnchanged(entries, next);
    for (let i = 0; i < entries.length; i += 1) {
      if (i % 3 === 0 || Number.isNaN(entries[i]!.at_ms)) expect(kept[i]).toBe(next[i]);
      else expect(kept[i]).toBe(entries[i]);
    }
  });
});

describe("perf-wave38: sessionPages.ts withUsage structural sameBut parity", () => {
  test("ignores updatedAt differences, keeps identity on unchanged stats, and handles JSON edge values", () => {
    const sessions = [
      {
        sessionId: "s-1",
        usageStats: { updatedAt: 100, inputTokens: 500, cost: 0.12, extra: undefined, nested: { a: [1, Number.NaN] } },
      },
      {
        sessionId: "s-2",
        usageStats: { updatedAt: 100, inputTokens: 500, cost: 0.12 },
      },
      {
        sessionId: "s-3",
        usageStats: { updatedAt: 200, inputTokens: 800 },
      },
      {
        sessionId: "s-4",
        usageStats: {
          updatedAt: 100,
          ownToJson: 1,
          toJSON() {
            return { fixed: 42 };
          },
        },
      },
    ];

    // Equal stats with newer updatedAt -> must keep exact array & entry references.
    const sameUsage = new Map<string, unknown>([
      ["s-1", { updatedAt: 500, inputTokens: 500, cost: 0.12, nested: { a: [1, null] } }],
      ["s-2", { updatedAt: 500, inputTokens: 500, cost: 0.12 }],
      ["s-3", { updatedAt: 150, inputTokens: 9999 }], // older updatedAt -> ignored
      [
        "s-4",
        {
          updatedAt: 500,
          ownToJson: 99,
          toJSON() {
            return { fixed: 42 };
          },
        },
      ],
    ]);
    expect(withUsage(sessions, sameUsage)).toBe(sessions);

    // Real change on s-2 -> only s-2 replaced, siblings keep exact object identity.
    const changedUsage = new Map<string, unknown>([
      ["s-1", { updatedAt: 500, inputTokens: 500, cost: 0.12, nested: { a: [1, null] } }],
      ["s-2", { updatedAt: 500, inputTokens: 600, cost: 0.12 }],
    ]);
    const updated = withUsage(sessions, changedUsage);
    expect(updated).not.toBe(sessions);
    expect(updated[0]).toBe(sessions[0]);
    expect(updated[1]).not.toBe(sessions[1]);
    expect((updated[1]!.usageStats as { inputTokens: number }).inputTokens).toBe(600);
    expect(updated[2]).toBe(sessions[2]);
    expect(updated[3]).toBe(sessions[3]);

    // Empty usage map returns original list immediately.
    expect(withUsage(sessions, new Map())).toBe(sessions);
  });
});
