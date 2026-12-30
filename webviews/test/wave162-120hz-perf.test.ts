import { describe, expect, test } from "bun:test";
import {
  applyCommand,
  commandSplice,
  matchCommands,
  shownName,
  slashNames,
  type SlashCommand,
} from "../src/agent-session/acpmux/slashCommands";
import { codeCardHeight, mergeRowRanges } from "../src/agent-session/acpmux/model";
import { chooserRows } from "../src/agent-session/acpmux/projectRepos";

describe("Wave 162 120Hz perf regressions", () => {
  describe("slashCommands", () => {
    const cmds: SlashCommand[] = [
      { name: "$emil-color", description: "Pick colors", source: "skill" },
      { name: "review", description: "Review PR", source: "agent" },
      { name: "browser-use", description: "Browser", source: "extension", insert: "@browser-use " },
    ];

    test("shownName, slashNames, matchCommands, commandSplice, and applyCommand match exact semantics", () => {
      expect(shownName(cmds[0]!)).toBe("emil-color");
      expect(shownName({ name: "$", description: "", source: "skill" })).toBe("$");

      const names = slashNames(cmds);
      expect(names.leading.has("$emil-color")).toBe(true);
      expect(names.leading.has("emil-color")).toBe(true);
      expect(names.leading.has("review")).toBe(true);
      expect(names.leading.has("browser-use")).toBe(false);
      expect(names.anywhere.has("emil-color")).toBe(true);
      expect(names.descriptions?.get("emil-color")).toBe("Pick colors");

      expect(matchCommands(cmds, "").map((m) => m.command.name)).toEqual(["$emil-color", "review", "browser-use"]);
      expect(matchCommands(cmds, "$emil").map((m) => m.command.name)).toEqual(["$emil-color"]);

      expect(commandSplice("color rest", { query: "emil", length: 5, leading: true }, "emil-color")).toEqual({
        back: 5,
        forward: 6,
        text: "/emil-color ",
      });
      expect(applyCommand("/rev foo", 4, cmds[1]!)).toEqual({ text: "/review foo", caret: 8 });
      expect(applyCommand("/brow foo", 5, cmds[2]!)).toEqual({ text: "@browser-use  foo", caret: 13 });
    });
  });

  describe("model", () => {
    test("mergeRowRanges filters empty ranges and merges overlapping/adjacent ranges cleanly", () => {
      expect(mergeRowRanges([{ first: 5, last: 5 }])).toEqual([]);
      expect(mergeRowRanges([{ first: 2, last: 6 }])).toEqual([{ first: 2, last: 6 }]);
      expect(
        mergeRowRanges([
          { first: 10, last: 15 },
          { first: 2, last: 6 },
          { first: 5, last: 10 },
          { first: 20, last: 22 },
          { first: 3, last: 1 },
        ]),
      ).toEqual([
        { first: 2, last: 15 },
        { first: 20, last: 22 },
      ]);
    });

    test("codeCardHeight estimates height with zero split() arrays and preserves Unicode whitespace info split", () => {
      const h1 = codeCardHeight("const a = 1;\nconst b = 2;", 'ts title="demo"', 400);
      const h2 = codeCardHeight("const a = 1;\nconst b = 2;\nconst c = 3;", "ts", 400);
      expect(h1).toBeGreaterThan(0);
      expect(h2).toBeGreaterThan(h1);
      // Full-width ideographic space (\u3000) still separates the language token from fence attributes.
      const asciiInfo = codeCardHeight("a\nb", 'text title="tree"', 400);
      const unicodeSpaceInfo = codeCardHeight("a\nb", 'text\u3000title="tree"', 400);
      expect(unicodeSpaceInfo).toBe(asciiInfo);
    });
  });

  describe("projectRepos", () => {
    test("chooserRows groups local repo worktrees and filters queries cleanly", () => {
      const projects = [
        {
          cwd: "/Users/dev/repos/cmux",
          label: "cmux",
          repo: { root: "/Users/dev/repos/cmux", name: "cmux", branch: "main" },
        },
        {
          cwd: "/Users/dev/repos/cmux-wt/feat-a",
          label: "feat-a",
          repo: {
            root: "/Users/dev/repos/cmux",
            top: "/Users/dev/repos/cmux-wt/feat-a",
            name: "cmux",
            branch: "feat-a",
          },
        },
        { cwd: "/Users/dev/scratch", label: "scratch" },
        { cwd: "/srv/remote", label: "remote-box", peer: "test-host-1", host: "test-host-1" },
      ];
      expect(chooserRows(projects, "").map((p) => p.label)).toEqual(["cmux", "scratch", "remote-box"]);
      expect(chooserRows(projects, "feat-a").map((p) => p.label)).toEqual(["feat-a"]);
      expect(chooserRows(projects, "test-host").map((p) => p.label)).toEqual(["remote-box"]);
    });
  });
});
