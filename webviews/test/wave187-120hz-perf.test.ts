import { describe, expect, test } from "bun:test";
import {
  folderDisplayName,
  matchingFolderEnvironment,
  quickRowsFromEnvironment,
  mergeQuickRows,
  buildQuickDraftPatch,
} from "../src/agent-session/acpmux/cloudOptions/envQuick";
import { projectRows, byRecentUse } from "../src/agent-session/acpmux/projectRepos";
import {
  annotationTag,
  attachmentChars,
  withinDraftCap,
} from "../src/agent-session/acpmux/annotations/annotationModel";
import { profileRows } from "../src/agent-session/acpmux/newtab/screenModel";

describe("wave 187 120Hz perf parity", () => {
  test("envQuick folderDisplayName, matchingFolderEnvironment, quickRowsFromEnvironment, mergeQuickRows, buildQuickDraftPatch", () => {
    expect(folderDisplayName("/Users/me/cmuxterm-hq///")).toBe("cmuxterm-hq");
    expect(folderDisplayName("C:\\work\\repo\\")).toBe("repo");
    expect(folderDisplayName("///")).toBeUndefined();

    const envs = [
      {
        id: "team-1",
        name: "cmux",
        repo: "manaflow-ai/cmux",
        scope: "team",
        env_vars: [{ name: "A", value: "1" }],
        secrets: [{ name: "OPENAI_API_KEY" }],
      },
      { id: "pers-1", name: "cmux", repo: "manaflow-ai/cmux", scope: "personal", env_vars: [], secrets: [] },
    ] as unknown as Parameters<typeof matchingFolderEnvironment>[0];
    expect(matchingFolderEnvironment(envs, "/Users/me/cmux", "manaflow-ai/cmux")?.id).toBe("pers-1");
    expect(matchingFolderEnvironment(envs, "/Users/me/cmux")?.id).toBe("pers-1");

    const rows = quickRowsFromEnvironment(envs[0]!);
    expect(rows.map((r) => [r.name, r.value, r.storedSecret])).toEqual([
      ["A", "1", undefined],
      ["OPENAI_API_KEY", "", true],
    ]);

    const merged = mergeQuickRows(rows, 0, [{ name: "B", value: "2" }], false);
    expect(merged.some((r) => r.name === "B" && r.value === "2")).toBe(true);

    const draft = buildQuickDraftPatch(envs[0]!, [
      { id: "1", name: "A", value: "1" },
      { id: "2", name: "  ", value: "" },
    ]);
    expect(draft.patch.remove_secrets).toEqual(["OPENAI_API_KEY"]);
  });

  test("projectRepos projectRows and byRecentUse", () => {
    const projects = [
      { cwd: "/a", label: "a" },
      { cwd: "/b", label: "b" },
      { cwd: "/c", label: "c" },
    ];
    expect(byRecentUse(projects, []).map((p) => p.cwd)).toEqual(["/a", "/b", "/c"]);
    expect(byRecentUse(projects, ["/c", "/a"]).map((p) => p.cwd)).toEqual(["/c", "/a", "/b"]);
    expect(projectRows(projects).length).toBeGreaterThan(0);
  });

  test("annotationModel annotationTag, attachmentChars, and withinDraftCap unchanged fast path", () => {
    expect(annotationTag({ where: { kind: "file", path: "webviews/src/notes.md/", startLine: 4, endLine: 6 } })).toBe(
      "notes.md:4-6",
    );
    expect(annotationTag({ where: { kind: "file", path: "README.md", startLine: 9 } })).toBe("README.md:9");
    expect(attachmentChars({ data: "abcd", text: "ef", poster: "gh" })).toBe(8);
    const unchanged = [{ id: "1", text: "hi", source: "reply" as const }] as unknown as Parameters<
      typeof withinDraftCap
    >[0];
    expect(withinDraftCap(unchanged)).toBe(unchanged);
  });

  test("screenModel profileRows preserves ranking and taken check", () => {
    const rows = profileRows("Work", "https://example.com", [
      { id: "p1", name: "Personal" },
      { id: "p2", name: "Work", color: "#fff" },
    ]);
    expect(rows[0]).toMatchObject({ type: "profile", id: "p2", name: "Work", color: "#fff" });
    expect(rows[rows.length - 1]).toEqual({ type: "newProfile", url: "https://example.com" });
  });
});
