import { describe, expect, test } from "bun:test";
import { SessionPager, withSession } from "../src/agent-session/acpmux/sessionPages";
import { mergeDotenv, parseDotenv, pasteVariables, type DotenvPair } from "../src/pages/shared/dotenv";
import {
  droppedRoutes,
  environmentPatch,
  scriptFits,
  secretHosts,
  SETUP_SCRIPT_BYTES,
  validateEnvironment,
  type CloudEnvironment,
  type EnvironmentDraft,
  type EnvironmentPatch,
} from "../src/pages/cloud/environmentModel";
import { assigneeChoices, inboxGroups, sessionFor, sessionsByTask, type Mirror } from "../src/pages/tasks/model";
import type { Session, Task } from "../src/pages/tasks/types";
import { guestMention, mentionItems } from "../src/agent-session/acpmux/mentionItems";
import { matchRuns, type Run } from "../src/agent-session/acpmux/fileSearchModel";
import { shareView, type ChatShare } from "../src/agent-session/acpmux/share/shareState";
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

describe("perf-wave70: agent-session/acpmux/sessionPages", () => {
  type Sum = { sessionId: string; peer?: string; updatedAt?: number; tag?: string };

  function refNewestFirst(a: Sum, b: Sum): number {
    const ua = typeof a.updatedAt === "number" ? a.updatedAt : 0;
    const ub = typeof b.updatedAt === "number" ? b.updatedAt : 0;
    const order = (x: string | undefined, y: string | undefined) =>
      x === y ? 0 : x === undefined ? -1 : y === undefined ? 1 : x < y ? -1 : 1;
    return ub - ua || order(a.sessionId, b.sessionId) || order(a.peer, b.peer);
  }

  function refWithSession(list: readonly Sum[], row: Sum): Sum[] {
    const key = `${row.sessionId}\u0000${row.peer ?? ""}`;
    return [...list.filter((held) => `${held.sessionId}\u0000${held.peer ?? ""}` !== key), row].sort(refNewestFirst);
  }

  test("withSession matches reference implementation across 120 randomized sorted and unsorted lists", () => {
    const rand = mulberry32(0x70a1);
    for (let trial = 0; trial < 120; trial += 1) {
      const n = Math.floor(rand() * 35);
      const list: Sum[] = [];
      for (let i = 0; i < n; i += 1) {
        list.push({
          sessionId: `s-${Math.floor(rand() * 14)}`,
          peer: rand() < 0.35 ? `peer-${Math.floor(rand() * 3)}` : undefined,
          updatedAt: rand() < 0.1 ? Number.NaN : Math.floor(rand() * 8) * 100,
          tag: `old-${i}`,
        });
      }
      if (trial % 2 === 0) list.sort(refNewestFirst);
      const row: Sum = {
        sessionId: `s-${Math.floor(rand() * 14)}`,
        peer: rand() < 0.35 ? `peer-${Math.floor(rand() * 3)}` : undefined,
        updatedAt: rand() < 0.1 ? Number.NaN : Math.floor(rand() * 8) * 100,
        tag: "new",
      };
      expect(withSession(list, row)).toEqual(refWithSession(list, row));
    }
  });

  test("SessionPager.settle merges purged and changed sessions in exact newestFirst order", () => {
    const pager = new SessionPager<Sum>(async () => new Promise(() => {}));
    void pager.first();
    try {
      const base: Sum[] = [
        { sessionId: "s-3", updatedAt: 300 },
        { sessionId: "s-2", updatedAt: 200 },
        { sessionId: "s-1", updatedAt: 100 },
      ];
      pager.changedSession({ sessionId: "s-1", updatedAt: 400, tag: "bumped" });
      pager.changedSession({ sessionId: "s-4", updatedAt: 200, tag: "tied" });
      pager.purgedSession("s-3");
      expect(pager.settle(base)).toEqual([
        { sessionId: "s-1", updatedAt: 400, tag: "bumped" },
        { sessionId: "s-2", updatedAt: 200 },
        { sessionId: "s-4", updatedAt: 200, tag: "tied" },
      ]);
    } finally {
      pager.stop();
    }
  });
});

describe("perf-wave70: pages/shared/dotenv", () => {
  type Row = { id: string; name: string; value: string };

  function refPasteVariables(rows: readonly Row[], index: number, pairs: readonly DotenvPair[]): (Row | DotenvPair)[] {
    const fresh = pairs.filter((pair) => !rows.some((row, at) => at !== index && row.name === pair.name));
    const next: (Row | DotenvPair)[] = rows.map((row, at) => {
      const pasted = at === index ? undefined : pairs.find((pair) => pair.name === row.name);
      return pasted ?? row;
    });
    next.splice(index, 1, ...fresh);
    return next;
  }

  function refMergeDotenv(
    rows: readonly Row[],
    index: number,
    pairs: readonly DotenvPair[],
    replaceAt: boolean,
  ): Row[] {
    const byName = new Map(pairs.map((pair) => [pair.name, pair.value]));
    const target = rows[index];
    const targetBlank = target !== undefined && target.name === "" && target.value === "";
    const targetMatched = target !== undefined && target.name !== "" && byName.has(target.name);
    const replace = target !== undefined && (targetBlank || (replaceAt && !targetMatched));
    const kept = rows.filter((_, at) => !(replace && at === index));
    const next = kept.map((row) => (byName.has(row.name) ? { ...row, value: byName.get(row.name)! } : row));
    const fresh = pairs
      .filter((pair) => !kept.some((row) => row.name === pair.name))
      .map((pair) => ({ id: `new-${pair.name}`, ...pair }));
    let at = Math.min(replace ? index : index + 1, next.length);
    if (!replace && targetMatched) {
      while (at < next.length && byName.has(next[at]!.name)) at += 1;
    }
    next.splice(at, 0, ...fresh);
    return next;
  }

  test("pasteVariables and mergeDotenv match O(N*M) references across 150 randomized cases with duplicates", () => {
    const rand = mulberry32(0x70b2);
    const pool = ["", "A", "B", "C", "D", "E", "F", "G"];
    for (let trial = 0; trial < 150; trial += 1) {
      const n = Math.floor(rand() * 14);
      const m = Math.floor(rand() * 12);
      const rows: Row[] = Array.from({ length: n }, (_, i) => {
        const name = pool[Math.floor(rand() * pool.length)]!;
        return { id: `r-${i}`, name, value: name === "" && rand() < 0.5 ? "" : `v-${i}` };
      });
      const pairs: DotenvPair[] = Array.from({ length: m }, (_, i) => ({
        name: pool[1 + Math.floor(rand() * (pool.length - 1))]!,
        value: `p-${i}`,
      }));
      const idx = Math.floor(rand() * Math.max(1, n + 1));
      const replaceAt = rand() < 0.5;
      expect(pasteVariables(rows, idx, pairs)).toEqual(refPasteVariables(rows, idx, pairs));
      expect(mergeDotenv(rows, idx, pairs, (pair) => ({ id: `new-${pair.name}`, ...pair }), replaceAt)).toEqual(
        refMergeDotenv(rows, idx, pairs, replaceAt),
      );
    }
  });

  test("parseDotenv handles BOM, comments, export prefix, and duplicate overrides", () => {
    const parsed = parseDotenv('\ufeff# comment\nexport FOO="bar\\nbaz"\nFOO=final\nBAR=1 # trailing\n');
    expect(parsed).toEqual([
      { name: "FOO", value: "final" },
      { name: "BAR", value: "1" },
    ]);
    expect(parseDotenv("   # only comments\n")).toBeNull();
  });
});

describe("perf-wave70: pages/cloud/environmentModel", () => {
  test("scriptFits matches TextEncoder across ASCII, multi-byte BMP, emoji surrogate pairs, and unpaired surrogates", () => {
    const encoder = new TextEncoder();
    const cases = [
      "",
      "a".repeat(SETUP_SCRIPT_BYTES),
      "a".repeat(SETUP_SCRIPT_BYTES + 1),
      "é".repeat(SETUP_SCRIPT_BYTES / 2),
      "é".repeat(SETUP_SCRIPT_BYTES / 2) + "a",
      "🚀".repeat(SETUP_SCRIPT_BYTES / 4),
      "🚀".repeat(SETUP_SCRIPT_BYTES / 4) + "a",
      "\ud800".repeat(Math.floor(SETUP_SCRIPT_BYTES / 3)) + "ab",
      "x".repeat(22_000) + "中".repeat(14_000),
    ];
    for (const script of cases) {
      expect(scriptFits(script)).toBe(encoder.encode(script).byteLength <= SETUP_SCRIPT_BYTES);
    }
  });

  test("droppedRoutes, validateEnvironment, secretHosts, and environmentPatch preserve exact semantics", () => {
    expect(secretHosts("  API.Example.com, edge.example.com api.example.com  ")).toEqual([
      "api.example.com",
      "edge.example.com",
    ]);
    expect(secretHosts(undefined)).toEqual([]);

    const reply: CloudEnvironment = {
      id: "env-1",
      scope: "personal",
      name: "prod",
      is_default: false,
      repo: "org/repo",
      ref: "main",
      setup_script: null,
      env_vars: [{ name: "A", value: "1" }],
      secrets: [
        { name: "KEEP", updated_at: "2026-01-01T00:00:00Z", hosts: ["b.example.com", "a.example.com"] },
        {
          name: "HEADER_DIFF",
          updated_at: "2026-01-01T00:00:00Z",
          hosts: ["a.example.com"],
          header: { name: "x-other", format: "Bearer {value}" },
        },
        { name: "REMOVED", updated_at: "2026-01-01T00:00:00Z", hosts: ["a.example.com"] },
      ],
      network: { mode: "full", package_managers: true, domains: [] },
      created_at: "2026-01-01T00:00:00Z",
      updated_at: "2026-01-01T00:00:00Z",
      updated_by: "u1",
    };
    const patch: EnvironmentPatch = {
      set_secrets: [
        {
          name: "KEEP",
          hosts: ["a.example.com", "b.example.com"],
          header: { name: "Authorization", format: "Bearer {value}" },
        },
        { name: "HEADER_DIFF", hosts: ["a.example.com"], header: { name: "x-api-key", format: "Bearer {value}" } },
        { name: "MISSING", hosts: ["a.example.com"] },
        { name: "NO_HOSTS" },
      ],
    };
    expect(droppedRoutes(patch, reply)).toEqual(["HEADER_DIFF", "MISSING"]);

    // Priority order in validateEnvironment: hosts before hostless before value/header/route.
    const draft: EnvironmentDraft = {
      name: "prod",
      repo: "org/repo",
      ref: "main",
      script: "echo ok",
      variables: [{ id: "v1", name: "A", value: "1" }],
      secrets: [
        { id: "s1", name: "S1", value: "bad\nval", hosts: "api.example.com" },
        { id: "s2", name: "S2", value: "ok", hosts: "" },
        { id: "s3", name: "S3", value: "ok", hosts: "not a valid host!" },
      ],
      network: { mode: "full", package_managers: true, domains: [] },
    };
    expect(validateEnvironment(draft, { routes: true })).toBe("hosts");
    draft.secrets[2]!.hosts = "api.example.com";
    expect(validateEnvironment(draft, { routes: true })).toBe("hostless");
    draft.secrets[1]!.hosts = "api.example.com";
    expect(validateEnvironment(draft, { routes: true })).toBe("value");

    const envPatch = environmentPatch(reply, {
      ...draft,
      secrets: [
        { id: "s1", name: "KEEP", value: "", hosts: "b.example.com, a.example.com" },
        { id: "s2", name: "HEADER_DIFF", value: "", hosts: "c.example.com" },
      ],
    });
    expect(envPatch.set_secrets).toEqual([{ name: "HEADER_DIFF", hosts: ["c.example.com"] }]);
    expect(envPatch.remove_secrets).toEqual(["REMOVED"]);
  });
});

describe("perf-wave70: pages/tasks/model", () => {
  test("sessionsByTask, sessionFor, inboxGroups, and assigneeChoices match exact ordering semantics", () => {
    const mkSession = (
      id: string,
      task: string,
      status: Session["status"],
      harness: string,
      onBehalf: string,
    ): Session =>
      ({
        id,
        task,
        status,
        agent: { harness, on_behalf_of: onBehalf },
      }) as Session;

    const sessions = new Map<string, Session>([
      ["asess_03", mkSession("asess_03", "t1", "working", "codex", "u2")],
      ["asess_01", mkSession("asess_01", "t1", "done", "claude", "u1")],
      ["asess_02", mkSession("asess_02", "t1", "working", "custom-a", "u3")],
      ["asess_05", mkSession("asess_05", "t2", "done", "custom-b", "u1")],
      ["asess_04", mkSession("asess_04", "t2", "failed", "opencode", "u4")],
    ]);
    const byTask = sessionsByTask(sessions);
    // Live with lowest id wins for t1 (asess_02 < asess_03).
    expect(byTask.get("t1")?.id).toBe("asess_02");
    // All terminal for t2: highest id wins (asess_05 > asess_04).
    expect(byTask.get("t2")?.id).toBe("asess_05");

    const mirror = { me: { kind: "user", id: "u1" }, sessions } as unknown as Mirror;
    expect(sessionFor(mirror, "t1")?.id).toBe("asess_02");
    expect(sessionFor(mirror, "t2")?.id).toBe("asess_05");
    expect(sessionFor(mirror, "missing")).toBeUndefined();

    const tasks = [
      { id: "a", category: "started", priority: "low", attention: "review", updated_at: 10 },
      { id: "b", category: "started", priority: "urgent", attention: "review", updated_at: 5 },
      { id: "c", category: "completed", priority: "urgent", attention: "review", updated_at: 99 },
      {
        id: "d",
        category: "backlog",
        priority: "medium",
        assignee: { kind: "user", id: "u1" },
        delegate: { harness: "zeta", on_behalf_of: "u5" },
        updated_at: 20,
      },
      { id: "e", category: "backlog", priority: "high", updated_at: 15 },
    ] as unknown as Task[];

    const groups = inboxGroups(tasks, mirror.me);
    expect(groups.map((g) => [g.id, g.tasks.map((t) => t.id)])).toEqual([
      ["needsInput", []],
      ["review", ["b", "a"]],
      ["failed", []],
      ["mine", ["d"]],
      ["rest", ["e"]],
    ]);

    expect(assigneeChoices(mirror, tasks)).toEqual({
      people: ["u1", "u2", "u3", "u4", "u5"],
      agents: ["claude", "codex", "opencode", "custom-a", "custom-b", "zeta"],
    });

    // Duplicate terminal session IDs in a non-canonical map prefer the last-seen entry (matching sessions.at(-1)).
    const first = mkSession("asess_dup", "t_dup", "done", "claude", "u1");
    const second = mkSession("asess_dup", "t_dup", "failed", "codex", "u2");
    const dupSessions = new Map<string, Session>([
      ["key-1", first],
      ["key-2", second],
    ]);
    expect(sessionsByTask(dupSessions).get("t_dup")).toBe(second);
    expect(sessionFor({ me: mirror.me, sessions: dupSessions } as unknown as Mirror, "t_dup")).toBe(second);
  });
});

describe("perf-wave70: agent-session/acpmux/mentionItems", () => {
  test("guestMention fast path and code-fence handling preserve exact matches", () => {
    const catalog = [
      { id: "codex", name: "Codex", kind: "agent", pickable: true },
      { id: "claude", name: "Claude", kind: "agent", pickable: true },
    ] as unknown as AcpmuxSnapshot["catalog"];

    expect(guestMention("no mention here at all", catalog)).toBeUndefined();
    expect(guestMention("inline `@codex` then @claude check this", catalog)).toEqual({
      harnessId: "claude",
      question: "inline `@codex` then  check this",
    });
    expect(guestMention("```ts\n@codex\n```\nhello", catalog)).toBeUndefined();
  });

  test("mentionItems deduplicates recent files/folders and enforces exact short-word basename matches", () => {
    const items = mentionItems({
      query: "go",
      files: [
        { path: "src/go", matches: [4, 5] },
        { path: "src/good.ts", matches: [4, 5] },
      ],
      recent: [
        { kind: "folder", path: "packages/go/" },
        { kind: "file", path: "src/go" },
        { kind: "file", path: "cmd/go" },
      ],
    });
    const paths = items
      .filter((item): item is Extract<typeof item, { path: string }> => item.kind === "file" || item.kind === "folder")
      .map((item) => `${item.kind}:${item.path}`);
    expect(paths).toEqual(["folder:packages/go/", "file:src/go", "file:cmd/go"]);

    // Unicode case-folding that expands UTF-16 length ("İ".toLowerCase() === "i\u0307") and root "/" path.
    for (const query of ["İ", "i\u0307"]) {
      const unicodeItems = mentionItems({
        query,
        files: [{ path: "src/İ" }, { path: "src/İ/" }, { path: "/" }],
        recent: [{ kind: "folder", path: "pkg/İ/" }],
      });
      const unicodeFilePaths = unicodeItems.flatMap((item) => (item.kind === "file" ? [item.path] : []));
      expect(unicodeFilePaths).toEqual(["src/İ", "src/İ/"]);
      expect(unicodeItems.some((item) => item.kind === "folder" && item.path === "pkg/İ/")).toBe(true);
    }
    const rootNoMatch = mentionItems({
      query: "a",
      files: [{ path: "/" }],
    });
    expect(rootNoMatch.some((item) => item.kind === "file" && item.path === "/")).toBe(false);
    const rootSlash = mentionItems({
      query: "/",
      files: [{ path: "/" }],
    });
    expect(rootSlash.some((item) => item.kind === "file" && item.path === "/")).toBe(true);
  });

  test("matchRuns matches reference across sorted, unsorted, duplicate, and out-of-bounds match arrays", () => {
    function refMatchRuns(path: string, matches: number[] = []): { dir: Run[]; name: Run[] } {
      const hit = new Set(matches);
      const slash = path.lastIndexOf("/");
      const runs = (from: number, to: number) => {
        const out: Run[] = [];
        for (let index = from; index < to; index += 1) {
          const matched = hit.has(index);
          const last = out[out.length - 1];
          if (last && last.matched === matched) last.text += path[index];
          else out.push({ text: path[index]!, matched });
        }
        return out;
      };
      return { dir: runs(0, Math.max(slash, 0)), name: runs(slash + 1, path.length) };
    }
    const rand = mulberry32(0x70d4);
    const samplePaths = ["", "file.ts", "/root.ts", "src/dir/", "webviews/src/agent-session/acpmux/fileSearchModel.ts"];
    for (let trial = 0; trial < 120; trial += 1) {
      const path = samplePaths[trial % samplePaths.length]!;
      const k = Math.floor(rand() * 14);
      const matches: number[] = [];
      for (let i = 0; i < k; i += 1) matches.push(Math.floor(rand() * (path.length + 4)) - 2);
      if (trial % 2 === 0) matches.sort((a, b) => a - b);
      expect(matchRuns(path, matches)).toEqual(refMatchRuns(path, matches));
    }
  });
});

describe("perf-wave70: agent-session/acpmux/share/shareState", () => {
  function refShareView(shares: readonly ChatShare[]) {
    const open = shares.filter((s) => s.state === "active" || s.state === "provisioning");
    const people = new Map<
      string,
      { account: string; role: ChatShare["invitees"][number]["role"]; joined: boolean; opened: boolean }
    >();
    for (const share of open) {
      for (const invitee of share.invitees) {
        if (invitee.state !== "invited") continue;
        const theirs = share.guests.filter((g) => g.account === invitee.account);
        const joined = theirs.some((g) => g.joined);
        const opened = theirs.length > 0;
        const known = people.get(invitee.account);
        if (known) {
          known.joined ||= joined;
          known.opened ||= opened;
        } else people.set(invitee.account, { account: invitee.account, role: invitee.role, joined, opened });
      }
    }
    const links = open.filter((s) => s.role === "view");
    const inviteShare = [...open]
      .filter((s) => s.invitees.some((inv) => inv.state === "invited"))
      .sort((a, b) => b.createdAt - a.createdAt)[0];
    const requests = new Map<string, NonNullable<ChatShare["requests"]>[number]>();
    for (const share of open) {
      for (const req of share.requests ?? []) {
        if (people.has(req.account) || requests.has(req.account)) continue;
        requests.set(req.account, req);
      }
    }
    const guestsNow = links.reduce((c, s) => c + s.guests.filter((g) => g.joined).length, 0);
    return {
      people: [...people.values()],
      general: links.length > 0 ? ("anyone" as const) : ("restricted" as const),
      links,
      inviteUrl: inviteShare?.inviteUrl ?? null,
      guestsNow,
      requests: [...requests.values()].sort((a, b) => a.requestedAt - b.requestedAt),
    };
  }

  test("shareView matches O(I*G) reference implementation across 100 randomized share graphs", () => {
    const rand = mulberry32(0x70c3);
    const states = ["active", "provisioning", "revoked", "expired"];
    const roles: Array<"view" | "talk" | null> = ["view", "talk", null];
    for (let trial = 0; trial < 100; trial += 1) {
      const shareCount = Math.floor(rand() * 8);
      const shares: ChatShare[] = Array.from({ length: shareCount }, (_, s) => ({
        shareId: `sh-${s}`,
        state: states[Math.floor(rand() * states.length)]!,
        url: `https://example.com/s/${s}`,
        inviteUrl: rand() < 0.8 ? `https://example.com/i/${s}` : null,
        role: roles[Math.floor(rand() * roles.length)]!,
        createdAt: Math.floor(rand() * 5) * 100,
        expiresAt: 999999,
        usesLeft: 10,
        invitees: Array.from({ length: Math.floor(rand() * 10) }, () => ({
          account: `a-${Math.floor(rand() * 8)}`,
          role: rand() < 0.5 ? "talk" : "view",
          state: rand() < 0.75 ? "invited" : "revoked",
          joined: false,
        })),
        guests: Array.from({ length: Math.floor(rand() * 12) }, (_, g) => ({
          guestId: `g-${s}-${g}`,
          name: `G${g}`,
          account: rand() < 0.25 ? null : `a-${Math.floor(rand() * 8)}`,
          role: "view",
          joined: rand() < 0.5,
        })),
        requests: Array.from({ length: Math.floor(rand() * 6) }, (_, r) => ({
          account: `a-${Math.floor(rand() * 10)}`,
          name: `R${r}`,
          avatarUrl: null,
          requestedAt: Math.floor(rand() * 10) * 10,
        })),
      }));
      expect(shareView(shares)).toEqual(refShareView(shares));
    }
  });
});
