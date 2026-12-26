import { describe, expect, test } from "bun:test";
import { folderFields, SessionsBy, type AcpmuxSessionEntry } from "../src/agent-session/acpmux/sessionList";
import { nextExpiry, ROW_HOLD_MS, steadyRows, type SteadyState } from "../src/agent-session/acpmux/newtab/steadyRows";
import { backgroundGroups, type BackgroundInput } from "../src/agent-session/acpmux/backgroundTasks/backgroundTasks";
import {
  environmentDraft,
  environmentPatch,
  secretDeliveryChanged,
  type CloudEnvironment,
} from "../src/pages/cloud/environmentModel";

describe("perf-wave40: sessionList.ts SessionsBy structural equality parity", () => {
  test("keeps slice reference when tracked fields are unchanged and updates on semantic field diff", () => {
    const slice = new SessionsBy(folderFields);
    const base: AcpmuxSessionEntry[] = Array.from({ length: 40 }, (_, i) => ({
      sessionId: `s-${i}`,
      cwd: `/repo/p-${i % 5}`,
      host: i % 3 === 0 ? "cloud-1" : undefined,
      hostKind: i % 3 === 0 ? "cloud" : "local",
      peer: i % 3 === 0 ? "cloud-1" : undefined,
      status: "idle",
      updatedAt: 1_700_000_000_000 + i * 1000,
    }));
    const first = slice.of(base);
    expect(first).toBe(base);

    // Changing only non-folder fields (e.g., status or remote updatedAt) keeps the exact previous slice identity.
    const sameFolders = base.map((s, i) =>
      i % 3 === 0
        ? { ...s, status: "running" as const, updatedAt: (s.updatedAt ?? 0) + 5_000 }
        : { ...s, status: "running" as const },
    );
    expect(slice.of(sameFolders)).toBe(first);

    // Changing a local session's cwd produces a new slice.
    const moved = sameFolders.map((s) => (s.sessionId === "s-1" ? { ...s, cwd: "/repo/moved" } : s));
    const afterMove = slice.of(moved);
    expect(afterMove).toBe(moved);
    expect(afterMove).not.toBe(first);
  });

  test("distinguishes top-level undefined vs null while coercing inside field arrays cleanly", () => {
    const slice = new SessionsBy(
      (entry) => [entry.cwd, (entry as unknown as { meta?: unknown }).meta ?? undefined] as readonly unknown[],
    );
    const a = [{ sessionId: "s-1", cwd: "/a", status: "idle" }] as unknown as AcpmuxSessionEntry[];
    const b = [{ sessionId: "s-1", cwd: "/a", status: "idle", meta: null }] as unknown as AcpmuxSessionEntry[];
    // Inside the field array, [cwd, undefined] and [cwd, null] serialize identically under JSON.stringify.
    const first = slice.of(a);
    expect(slice.of(b)).toBe(first);

    const c = [{ sessionId: "s-1", cwd: "/a", status: "idle", meta: { x: 1 } }] as unknown as AcpmuxSessionEntry[];
    expect(slice.of(c)).toBe(c);
  });
});

describe("perf-wave40: newtab/steadyRows.ts structural equality & hold behavior parity", () => {
  type Row = { id: string; label: string; meta?: { badge?: string; tags?: (string | undefined)[] } };
  const keyOf = (row: Row) => row.id;

  test("preserves exact state & row identity on equal updates, holds missing rows, and detects diffs", () => {
    const rows1: Row[] = [
      { id: "a", label: "Alpha", meta: { badge: "1", tags: ["x", undefined] } },
      { id: "b", label: "Beta", meta: { badge: "2" } },
      { id: "c", label: "Gamma" },
    ];
    const s1 = steadyRows(undefined, rows1, "al", 1_000, keyOf, "b");
    expect(s1.rows).toBe(rows1);

    // Identical content as fresh objects -> exact previous SteadyState returned.
    const rows1Clone: Row[] = [
      { id: "a", label: "Alpha", meta: { badge: "1", tags: ["x", undefined] } },
      { id: "b", label: "Beta", meta: { badge: "2" } },
      { id: "c", label: "Gamma" },
    ];
    const s2 = steadyRows(s1, rows1Clone, "al", 1_100, keyOf, "b");
    expect(s2).toBe(s1);

    // Drop "b" temporarily: held for ROW_HOLD_MS, nextExpiry reports remaining time.
    const s3 = steadyRows(s2, [rows1Clone[0]!, rows1Clone[2]!], "al", 1_200, keyOf, "b");
    expect(s3.rows.map(keyOf)).toEqual(["a", "b", "c"]);
    expect(nextExpiry(s3, 1_500)).toBe(ROW_HOLD_MS - 300);

    // Past ROW_HOLD_MS: held row expires.
    const s4: SteadyState<Row> = steadyRows(
      s3,
      [rows1Clone[0]!, rows1Clone[2]!],
      "al",
      1_200 + ROW_HOLD_MS,
      keyOf,
      "b",
    );
    expect(s4.rows.map(keyOf)).toEqual(["a", "c"]);
    expect(nextExpiry(s4, 3_000)).toBeUndefined();

    // Mutate nested meta field: only mutated row changes identity.
    const mutated: Row[] = [
      { id: "a", label: "Alpha", meta: { badge: "99", tags: ["x", undefined] } },
      { id: "c", label: "Gamma" },
    ];
    const s5 = steadyRows(s4, mutated, "al", 3_100, keyOf);
    expect(s5.rows[0]).not.toBe(s4.rows[0]);
    expect(s5.rows[1]).toBe(s4.rows[1]);
  });
});

describe("perf-wave40: backgroundTasks.ts single-pass split, collator, and command batching parity", () => {
  test("groups own commands and listed subagents with exact live/ended ordering and min/max timestamps", () => {
    const commands: BackgroundInput["commands"] = Array.from({ length: 30 }, (_, i) => ({
      id: `cmd-${String(30 - i).padStart(2, "0")}`,
      command: `bun test shard-${i}`,
      description: `Shard ${i}`,
      state: i < 5 ? "running" : i % 7 === 0 ? "failed" : i % 11 === 0 ? "stopped" : "completed",
      startedAt: 1_000 + i * 100,
      endedAt: i < 5 ? undefined : 2_000 + i * 200,
    })) as unknown as BackgroundInput["commands"];

    const input: BackgroundInput = {
      rows: [],
      views: {},
      commands,
      sessions: [],
      chatName: "Main",
      sessionId: "main",
      listed: [
        { id: "sub-root", name: "Root", parent: null, state: "running", startedAt: 500 },
        { id: "sub-child-1", name: "Child 1", parent: "sub-root", state: "done", startedAt: 600, endedAt: 900 },
        { id: "sub-child-2", name: "Child 2", parent: "sub-child-1", state: "failed", startedAt: 700, endedAt: 950 },
      ] as unknown as BackgroundInput["listed"],
    };

    const groups = backgroundGroups(input);
    expect(groups.length).toBe(2);
    expect(groups[0]!.id).toBe("agent:sub-root");
    expect(groups[0]!.finished.map((t) => t.id)).toEqual(["sub-child-2", "sub-child-1"]);
    expect(groups[1]!.id).toBe("commands");
    expect(groups[1]!.running.length).toBe(5);
    expect(groups[1]!.finished.length).toBe(25);
    expect(groups[1]!.startedAt).toBe(1_000);
    expect(groups[1]!.endedAt).toBeUndefined();
    // Verify running tasks sorted oldest first, finished tasks sorted latest end first.
    for (let i = 1; i < groups[1]!.running.length; i += 1) {
      expect((groups[1]!.running[i]!.startedAt ?? 0) >= (groups[1]!.running[i - 1]!.startedAt ?? 0)).toBe(true);
    }
    for (let i = 1; i < groups[1]!.finished.length; i += 1) {
      const prev = groups[1]!.finished[i - 1]!;
      const cur = groups[1]!.finished[i]!;
      expect((prev.endedAt ?? prev.startedAt ?? 0) >= (cur.endedAt ?? cur.startedAt ?? 0)).toBe(true);
    }
  });
});

describe("perf-wave40: pages/cloud/environmentModel.ts typed patch & secretDeliveryChanged parity", () => {
  test("produces empty patch for unchanged draft and exact minimal patch for each changed field", () => {
    const env: CloudEnvironment = {
      id: "env-1",
      scope: "personal",
      name: "Default Dev",
      is_default: false,
      repo: "manaflow-ai/cmux",
      ref: "feat-cmux-next",
      setup_script: "bun install",
      env_vars: [
        { name: "NODE_ENV", value: "development" },
        { name: "LOG_LEVEL", value: "info" },
      ],
      secrets: [
        {
          name: "API_TOKEN",
          updated_at: "2026-01-01T00:00:00Z",
          hosts: ["api.example.com"],
          header: { name: "x-api-key", format: "{value}" },
        },
        {
          name: "OPENAI_KEY",
          updated_at: "2026-01-01T00:00:00Z",
          hosts: ["api.openai.com"],
        },
      ],
      files: [{ path: ".env.local", content: "A=1" }, { path: "config.json" }],
      network: { mode: "limited", package_managers: true, domains: ["github.com", "npmjs.org"] },
      created_at: "2026-01-01T00:00:00Z",
      updated_at: "2026-01-01T00:00:00Z",
      updated_by: "leo",
    };

    const draft = environmentDraft(env);
    expect(environmentPatch(env, draft)).toEqual({});
    expect(secretDeliveryChanged(draft.secrets[0]!, env.secrets[0]!)).toBe(false);
    expect(secretDeliveryChanged(draft.secrets[1]!, env.secrets[1]!)).toBe(false);

    // Mutating env_vars, files, network, and secret delivery produces exact minimal patch.
    draft.variables[1]!.value = "debug";
    draft.files![0]!.content = "A=2";
    draft.network.domains.push("pypi.org");
    draft.secrets[0]!.hosts = "api.example.com, staging.example.com";

    expect(secretDeliveryChanged(draft.secrets[0]!, env.secrets[0]!)).toBe(true);
    const patch = environmentPatch(env, draft);
    expect(patch.env_vars).toEqual([
      { name: "NODE_ENV", value: "development" },
      { name: "LOG_LEVEL", value: "debug" },
    ]);
    expect(patch.files).toEqual([{ path: ".env.local", content: "A=2" }, { path: "config.json" }]);
    expect(patch.network).toEqual({
      mode: "limited",
      package_managers: true,
      domains: ["github.com", "npmjs.org", "pypi.org"],
    });
    expect(patch.set_secrets).toEqual([
      {
        name: "API_TOKEN",
        hosts: ["api.example.com", "staging.example.com"],
        header: { name: "x-api-key", format: "{value}" },
      },
    ]);
  });
});
