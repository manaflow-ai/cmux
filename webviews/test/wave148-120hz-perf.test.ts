import { describe, expect, test } from "bun:test";
import {
  buildQuickDirectoryPatch,
  buildQuickDirectoryRenamePatch,
  buildQuickDraftPatch,
  folderDisplayName,
  formatDotenv,
  matchingFolderEnvironment,
  mergeQuickRows,
  nestedEnvDirectories,
  normalizeDirectory,
  quickRowsForDirectory,
  quickRowsFromEnvironment,
  BLANK_ROW_ID,
} from "../src/agent-session/acpmux/cloudOptions/envQuick";
import {
  appendEvents,
  EVENTS_KEPT,
  notesOf,
  SPANS_SHOWN,
  spansOf,
  waterfall,
  type PerfEvent,
} from "../src/agent-session/acpmux/perfPanelModel";
import { featuredApps, orderScopes, parseRoute, scopeHeading } from "../src/pages/apps/model";
import { verifiedLooks } from "../src/pages/settings/customizeChecklist";
import type { CloudEnvironment } from "../src/pages/cloud/environmentModel";
import type { CatalogApp } from "../src/pages/apps/types";

describe("Wave 148 120Hz perf regressions", () => {
  describe("envQuick", () => {
    const mkEnv = (overrides: Partial<CloudEnvironment>): CloudEnvironment =>
      ({
        id: "env-1",
        name: "cmux",
        scope: "team",
        env_vars: [{ name: "EXISTING", value: "1" }],
        secrets: [{ name: "OLD_SECRET", hosts: ["api.openai.com"] }],
        files: [{ path: "./apps/web/.env", content: "FOO=bar\n" }],
        network: { mode: "full" },
        secret_routes_supported: true,
        ...overrides,
      }) as CloudEnvironment;

    test("folderDisplayName handles POSIX, Windows, and trailing slashes", () => {
      expect(folderDisplayName("/Users/me/cmuxterm-hq///")).toBe("cmuxterm-hq");
      expect(folderDisplayName("C:\\work\\repo\\")).toBe("repo");
      expect(folderDisplayName("///")).toBeUndefined();
      expect(folderDisplayName(undefined)).toBeUndefined();
    });

    test("matchingFolderEnvironment prefers personal scope on repo and name matches", () => {
      const teamRepo = mkEnv({ id: "team-r", name: "other", scope: "team", repo: "org/app" });
      const personalRepo = mkEnv({ id: "pers-r", name: "other2", scope: "personal", repo: "org/app" });
      expect(matchingFolderEnvironment([teamRepo, personalRepo], "/tmp/x", "ORG/APP")?.id).toBe("pers-r");
      expect(matchingFolderEnvironment([teamRepo], "/tmp/x", "ORG/APP")?.id).toBe("team-r");

      const teamName = mkEnv({ id: "team-n", name: "my-proj", scope: "team", repo: undefined });
      const personalName = mkEnv({ id: "pers-n", name: "MY-PROJ", scope: "personal", repo: undefined });
      expect(matchingFolderEnvironment([teamName, personalName], "/Users/me/my-proj/")?.id).toBe("pers-n");
      expect(matchingFolderEnvironment([teamName], "/Users/me/nope", "acme/my-proj")?.id).toBe("team-n");
    });

    test("quickRowsFromEnvironment, mergeQuickRows, and buildQuickDraftPatch preserve exact behavior", () => {
      const env = mkEnv({});
      const rows = quickRowsFromEnvironment(env);
      expect(rows.map((r) => [r.name, r.storedSecret])).toEqual([
        ["EXISTING", undefined],
        ["OLD_SECRET", true],
      ]);

      const merged = mergeQuickRows(
        [{ id: BLANK_ROW_ID, name: "", value: "" }],
        0,
        [
          { name: "A", value: "1" },
          { name: "B", value: "2" },
        ],
        true,
      );
      expect(merged.map((r) => `${r.name}=${r.value}`)).toEqual(["A=1", "B=2"]);
      expect(merged.every((r) => r.id !== BLANK_ROW_ID)).toBe(true);

      const draft = buildQuickDraftPatch(env, [
        { id: "1", name: "  ", value: "" },
        { id: "2", name: "BAD-NAME", value: "x" },
        { id: "3", name: "PLAIN", value: "hello" },
        { id: "4", name: "OPENAI_API_KEY", value: "sk-123" },
      ]);
      expect(draft.hasChanges).toBe(true);
      expect(draft.invalid).toEqual(["BAD-NAME"]);
      expect(draft.patch.env_vars).toEqual([{ name: "PLAIN", value: "hello" }]);
      expect(draft.patch.set_secrets).toEqual([{ name: "OPENAI_API_KEY", value: "sk-123", hosts: ["api.openai.com"] }]);
      expect(draft.patch.remove_secrets).toEqual(["OLD_SECRET"]);
    });

    test("nested directories, formatDotenv, directory patch, and rename patch work cleanly", () => {
      expect(normalizeDirectory("./apps/web/.env")).toBe("apps/web");
      expect(normalizeDirectory("../secret")).toBeNull();
      expect(
        formatDotenv([
          { name: "A", value: "plain" },
          { name: "B", value: 'hi "there"\n' },
        ]),
      ).toBe('A=plain\nB="hi \\"there\\"\\n"\n');
      const env = mkEnv({
        files: [
          { path: "./apps/web/.env", content: "FOO=1\n" },
          { path: "/apps/api/.env", content: "BAR=2\n" },
        ],
      });
      expect(nestedEnvDirectories(env)).toEqual(["apps/api", "apps/web"]);
      expect(quickRowsForDirectory(env, "apps/web").map((r) => `${r.name}=${r.value}`)).toEqual(["FOO=1"]);

      const patched = buildQuickDirectoryPatch(env, "apps/web", [{ id: "r1", name: "FOO", value: "9" }]);
      expect(patched.hasChanges).toBe(true);
      expect(patched.patch.files).toEqual([
        { path: "/apps/api/.env", content: "BAR=2\n" },
        { path: "apps/web/.env", content: "FOO=9\n" },
      ]);

      const renamed = buildQuickDirectoryRenamePatch(env, "apps/web", "apps/api");
      expect(renamed.hasChanges).toBe(true);
      expect(renamed.patch.files).toEqual([{ path: "apps/api/.env", content: "BAR=2\nFOO=1\n" }]);
    });
  });

  describe("perfPanelModel", () => {
    test("appendEvents caps at EVENTS_KEPT on overflow and replaces on restart", () => {
      const initial: PerfEvent[] = Array.from({ length: EVENTS_KEPT - 5 }, (_, i) => ({
        kind: "note",
        seq: i + 1,
        at: i,
        text: `n-${i}`,
      }));
      const batch: PerfEvent[] = Array.from({ length: 15 }, (_, i) => ({
        kind: "note",
        seq: EVENTS_KEPT - 4 + i,
        at: 1000 + i,
        text: `b-${i}`,
      }));
      const merged = appendEvents(initial, batch);
      expect(merged.length).toBe(EVENTS_KEPT);
      expect(merged[0]!.seq).toBe(11);
      expect(merged[merged.length - 1]!.seq).toBe(EVENTS_KEPT + 10);

      // Restart (incoming seq <= last) replaces kept and caps if incoming > EVENTS_KEPT.
      const bigRestart: PerfEvent[] = Array.from({ length: EVENTS_KEPT + 20 }, (_, i) => ({
        kind: "span",
        seq: i + 1,
        at: i,
        name: "s",
        ms: 1,
      }));
      const replaced = appendEvents(merged, bigRestart);
      expect(replaced.length).toBe(EVENTS_KEPT);
      expect(replaced[0]!.seq).toBe(21);
    });

    test("notesOf returns newest-first and spansOf caps newest-first at SPANS_SHOWN", () => {
      const events: PerfEvent[] = [];
      for (let i = 1; i <= SPANS_SHOWN + 25; i += 1) {
        events.push({ kind: "span", seq: i * 2 - 1, at: i, name: `s-${i}`, ms: i });
        if (i <= 3) events.push({ kind: "note", seq: i * 2, at: i, text: `note-${i}` });
      }
      expect(notesOf(events).map((n) => n.text)).toEqual(["note-3", "note-2", "note-1"]);
      const spans = spansOf(events);
      expect(spans.length).toBe(SPANS_SHOWN);
      expect(spans[0]!.name).toBe(`s-${SPANS_SHOWN + 25}`);
      expect(spans[spans.length - 1]!.name).toBe("s-26");
    });

    test("waterfall filters non-finite parts, scales to max end, and computes budget", () => {
      const wf = waterfall({
        ms: 20,
        budgetMs: 16,
        parts: [
          { name: "bad", startMs: Number.NaN, ms: 5 },
          { name: "layout", startMs: 0, ms: 10 },
          { name: "paint", startMs: 10, ms: 30 },
        ],
      });
      expect(wf.bars).toEqual([
        { name: "layout", ms: 10, left: 0, width: 25 },
        { name: "paint", ms: 30, left: 25, width: 75 },
      ]);
      expect(wf.budgetAt).toBe(40);
      expect(wf.over).toBe(true);
    });
  });

  describe("pages/apps/model", () => {
    test("parseRoute, scopeHeading, orderScopes, and featuredApps preserve exact semantics", () => {
      expect(parseRoute("#/installed?layout=list&app=cmux/cloud")).toMatchObject({
        tab: "installed",
        layout: "list",
        app: "cmux/cloud",
      });
      expect(parseRoute("features?features=chips")).toMatchObject({
        tab: "features",
        features: "chips",
      });

      const t = (k: string) => `T:${k}`;
      expect(scopeHeading("cloud:write", t)).toBe("T:store.scope.cloud");
      expect(scopeHeading("fs", t)).toBe("T:store.scope.files");
      expect(scopeHeading("unknown:x", t)).toBeUndefined();

      const ordered = orderScopes([
        { scope: "z:opt", risk: "restricted" as const, optional: true },
        { scope: "b:std", risk: "standard" as const, optional: false },
        { scope: "a:res", risk: "restricted" as const, optional: false },
        { scope: "c:sen", risk: "sensitive" as const, optional: false },
      ]);
      expect(ordered.map((s) => s.scope)).toEqual(["a:res", "c:sen", "b:std", "z:opt"]);

      const apps: CatalogApp[] = [
        {
          id: "a",
          name: "Beta",
          tier: "first-party",
          install_count: 5,
          description: "d",
          publisher: "p",
          categories: [],
          installed: false,
        },
        {
          id: "cmux/cloud",
          name: "Cloud",
          tier: "first-party",
          install_count: 0,
          description: "d",
          publisher: "p",
          categories: [],
          installed: false,
        },
        {
          id: "b",
          name: "Alpha",
          tier: "first-party",
          install_count: 10,
          description: "d",
          publisher: "p",
          categories: [],
          installed: false,
        },
      ] as unknown as CatalogApp[];
      expect(featuredApps(apps, 2).map((a) => a.id)).toEqual(["cmux/cloud", "b"]);
      expect(featuredApps(apps, 0)).toEqual([]);
    });
  });

  describe("customizeChecklist verifiedLooks", () => {
    test("skips needs-gated, non-look folders, and malformed JSON while sorting remaining folders", () => {
      const index = {
        repository: "github.com/manaflow-ai/cmux",
        ref: "feat-cmux-next",
        root: "examples",
        entries: [
          { kind: "look", path: "looks/blocked", needs: "pr#1" },
          { kind: "look", path: "looks/ember" },
        ],
      };
      const setups = new Map<string, string>([
        ["recipes/zeta", '{"id":"zeta","name":"Zeta","tagline":"z",}'],
        ["looks/blocked", '{"id":"blocked","name":"Blocked"}'],
        ["looks/alpha", '// comment\n{"id":"alpha","name":"Alpha","tagline":"a"}'],
        ["looks/broken", "{bad json"],
        ["other/ignored", '{"id":"ignored","name":"Ignored"}'],
      ]);
      expect(verifiedLooks(index, setups)).toEqual([
        {
          id: "alpha",
          name: "Alpha",
          tagline: "a",
          reference: "github.com/manaflow-ai/cmux/examples/looks/alpha@feat-cmux-next",
          folder: "looks/alpha",
        },
        {
          id: "zeta",
          name: "Zeta",
          tagline: "z",
          reference: "github.com/manaflow-ai/cmux/examples/recipes/zeta@feat-cmux-next",
          folder: "recipes/zeta",
        },
      ]);
    });
  });
});
