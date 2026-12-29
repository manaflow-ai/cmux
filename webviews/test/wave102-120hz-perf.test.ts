import { describe, expect, test } from "bun:test";
import { coversText, markerSpot } from "../src/annotations/markerClearance";
import { HALF, MARKER, spreadMarkers } from "../src/annotations/markerLayout";
import {
  createViewerAnnotationStore,
  sameViewerAnnotation,
  type ViewerAnnotation,
} from "../src/annotations/viewerAnnotationStore";
import {
  formatDotenv,
  normalizeDirectory,
  readDirectoryEnvVars,
  renameDirectoryEnvFile,
  writeDirectoryEnvVars,
} from "../src/pages/cloud/environmentDirectories";
import { environmentDraft, environmentPatch, type CloudEnvironment } from "../src/pages/cloud/environmentModel";

type TestWhere = { kind: "test"; path: string; line: number };
type TestAnnotation = ViewerAnnotation<TestWhere>;

describe("Wave 102 120Hz perf regressions", () => {
  test("spreadMarkers handles empty, single-element clamping, and multi-marker cascade without slice churn", () => {
    const empty: { x: number; y: number }[] = [];
    spreadMarkers(empty, 400);
    expect(empty).toEqual([]);

    const single = [{ x: 395, y: 40 }];
    spreadMarkers(single, 400);
    expect(single[0]!.x).toBe(400 - HALF);

    const overlapping = [
      { x: 100, y: 50 },
      { x: 105, y: 52 },
      { x: 110, y: 51 },
    ];
    spreadMarkers(overlapping, 400);
    expect(overlapping[0]!.x).toBe(100);
    // spreadMarkers places in ascending (y, x) reading order: y=50 -> y=51 -> y=52
    expect(overlapping[2]!.x).toBe(100 + MARKER + 2);
    expect(overlapping[1]!.x).toBe(100 + (MARKER + 2) * 2);
  });

  test("coversText and markerSpot compute clearance accurately", () => {
    const lines = [
      { top: 10, bottom: 26, left: 20, right: 200 },
      { top: 40, bottom: 56, left: 20, right: 120 },
    ];
    expect(coversText(lines, { top: 12, bottom: 20, left: 50, right: 90 })).toBe(true);
    expect(coversText(lines, { top: 26, bottom: 40, left: 50, right: 90 })).toBe(false);

    const spot = markerSpot(lines, [{ top: 40, bottom: 56, left: 60, right: 120 }], 120, 300);
    expect(spot.x).toBeGreaterThanOrEqual(120);
    expect(Number.isFinite(spot.y)).toBe(true);
  });

  test("viewerAnnotationStore sameViewerAnnotation and receive/change/settle/refuse work without Object.keys arrays", () => {
    const a: TestAnnotation = {
      id: "a1",
      text: "hello",
      annotation: "",
      number: 1,
      source: { messageId: "m1", startOffset: 0, endOffset: 5 },
      where: { kind: "test", path: "README.md", line: 3 },
    };
    const b: TestAnnotation = {
      where: { line: 3, path: "README.md", kind: "test" },
      source: { endOffset: 5, startOffset: 0, messageId: "m1" },
      text: "hello",
      id: "a1",
      number: 99,
    };
    expect(sameViewerAnnotation(a, b)).toBe(true);
    expect(sameViewerAnnotation(a, { ...b, annotation: "comment" })).toBe(false);

    const store = createViewerAnnotationStore<TestAnnotation, string>((raw, scope) => {
      const candidate = raw as Partial<TestAnnotation>;
      if (!candidate?.id || candidate.where?.path !== scope) return undefined;
      return candidate as TestAnnotation;
    });

    let ticks = 0;
    const unsub = store.subscribe(() => {
      ticks += 1;
    });
    store.receive({ annotations: [a] }, "README.md");
    expect(store.now()).toHaveLength(1);

    const updated: TestAnnotation = { ...a, annotation: "note" };
    store.change("a1", updated);
    expect(store.now()[0]?.annotation).toBe("note");

    // Stale echo does not clear pending; matching echo settles it
    store.receive({ annotations: [a] }, "README.md");
    expect(store.now()[0]?.annotation).toBe("note");

    store.receive({ annotations: [updated] }, "README.md");
    expect(store.now()[0]?.annotation).toBe("note");

    store.change("a1", null);
    expect(store.now()).toHaveLength(0);
    store.refuse("a1");
    expect(store.now()).toHaveLength(1);
    expect(ticks).toBeGreaterThan(0);
    unsub();
  });

  test("environmentDirectories formats, writes, reads, and renames nested .env files", () => {
    expect(normalizeDirectory("./apps/web/.env")).toBe("apps/web");
    expect(normalizeDirectory("../secret")).toBeNull();
    expect(
      formatDotenv([
        { name: "FOO", value: "bar" },
        { name: "MSG", value: 'hello "world"\nline2' },
      ]),
    ).toBe('FOO=bar\nMSG="hello \\"world\\"\\nline2"\n');

    const initial = writeDirectoryEnvVars([{ path: "README.md", content: "hi" }], "apps/web", [
      { name: "PORT", value: "3000" },
    ]);
    expect(readDirectoryEnvVars(initial, "apps/web")).toEqual([{ name: "PORT", value: "3000" }]);

    const withTarget = writeDirectoryEnvVars(initial, "apps/api", [
      { name: "PORT", value: "4000" },
      { name: "HOST", value: "localhost" },
    ]);
    const renamed = renameDirectoryEnvFile(withTarget, "apps/web", "apps/api");
    expect(readDirectoryEnvVars(renamed, "apps/web")).toEqual([]);
    expect(readDirectoryEnvVars(renamed, "apps/api")).toEqual([
      { name: "HOST", value: "localhost" },
      { name: "PORT", value: "3000" },
    ]);
    expect(renamed.some((f) => f.path === "README.md")).toBe(true);
  });

  test("environmentModel environmentPatch trims and deduplicates network domains and patches changed fields", () => {
    const original: CloudEnvironment = {
      id: "env-1",
      scope: "personal",
      created_at: "2026-01-01T00:00:00Z",
      updated_at: "2026-01-01T00:00:00Z",
      updated_by: "dev",
      name: "Default",
      is_default: false,
      repo: "manaflow-ai/cmux",
      ref: "main",
      setup_script: "bun install",
      env_vars: [{ name: "NODE_ENV", value: "development" }],
      secrets: [],
      files: [{ path: "apps/web/.env", content: "A=1\n" }],
      network: { mode: "limited", package_managers: true, domains: ["example.com"] },
    };

    const draft = environmentDraft(original);
    expect(environmentPatch(original, draft)).toEqual({});

    draft.network.domains = [" example.com ", "", "api.example.com", "example.com", "  api.example.com  "];
    draft.variables.push({ id: "v2", name: "DEBUG", value: "1" });
    const patch = environmentPatch(original, draft);
    expect(patch.network?.domains).toEqual(["example.com", "api.example.com"]);
    expect(patch.env_vars).toEqual([
      { name: "NODE_ENV", value: "development" },
      { name: "DEBUG", value: "1" },
    ]);
  });
});
