import { describe, expect, test } from "bun:test";
import { commandRead, programOf, programWords, ruleOf } from "../src/agent-session/acpmux/session-info/commandRules";
import {
  exactSettingsDestination,
  filterPages,
  filterRows,
  fuzzyWordMatch,
  modelSettingsMatches,
} from "../src/pages/settings/search";
import { byMachine, folderName } from "../src/pages/chief-views/model";
import type { ChiefAgent } from "../src/pages/chief-views/types";
import {
  engineChange,
  parseBackends,
  parseHistory,
  revisionChanges,
  type RevisionField,
} from "../src/pages/home-channels/chiefEditing";
import type { HomeChief } from "../src/pages/home-channels/types";
import type { ModelCatalog } from "../src/agent-session/acpmux/modelCatalogData";
import { CLOUD_MODELS_FOCUS } from "../src/pages/settings/router";
import { installCatalog } from "../src/pages/settings/strings";

const identityT = (key: string, values?: Record<string, string | number>) =>
  values ? `${key}:${JSON.stringify(values)}` : key;

describe("perf-wave74: commandRules", () => {
  test("quoted, escaped, Unicode whitespace, and substitution tokenization", () => {
    expect(
      programWords(`cd /tmp && ENV=1 timeout 30 ssh -p 2222 -o StrictHostKeyChecking=no user@box 'make test'`),
    ).toEqual(["ssh", "-p", "2222", "-o", "StrictHostKeyChecking=no", "user@box", "make test"]);
    expect(programWords(`echo "a\\"b\\nc" 'x y' foo\\ bar $(date +%s)`)).toEqual([
      "echo",
      'a"bnc',
      "x y",
      "foo bar",
      "$(date +%s)",
    ]);
    // Non-ASCII Unicode whitespace (U+00A0 NBSP) breaks words in readWord identically to /[\s;|]/.
    expect(programWords("git\u00a0push")).toEqual(["git", "", "push"]);
    expect(programWords(`echo "" ''`)).toEqual(["echo", "", ""]);
  });

  test("programOf matches split('/').pop() across edge cases", () => {
    const cases = ["", "/", "///", "git", "/usr/bin/git", "a/b/", "foo///bar"];
    for (const c of cases) {
      expect(programOf([c])).toBe(c.split("/").pop() ?? "");
    }
    expect(programOf([])).toBe("");
  });

  test("hoisted rules parse gh, git, docker, ssh, xcodebuild, wait-for-file, sleep, fallback", () => {
    expect(ruleOf("gh pr merge 123 -R manaflow-ai/cmux")?.read).toEqual({
      key: "commandRules.merging",
      values: { target: "cmux#123" },
      link: { url: "https://github.com/manaflow-ai/cmux/pull/123" },
    });
    expect(ruleOf("git -C repo push -u origin HEAD:refs/heads/feat/perf")?.read).toEqual({
      key: "commandRules.pushingBranch",
      values: { branch: "feat/perf" },
    });
    expect(ruleOf("git clone --depth 1 git@github.com:org/repo.git/")?.read).toEqual({
      key: "commandRules.cloning",
      values: { target: "repo" },
    });
    expect(ruleOf("git clone ///")).toBeUndefined();
    expect(ruleOf("docker run --rm -e FOO=1 -p 8080:8080 alpine:3.20@sha256:abc")?.read).toEqual({
      key: "commandRules.runningImage",
      values: { image: "alpine:3.20" },
    });
    expect(ruleOf("ssh -p 2222 -i ~/.ssh/id ops@host-a 'bun test test/foo.test.ts'")?.read).toEqual({
      key: "commandRules.onHost",
      values: { host: "host-a" },
      inner: "bun test test/foo.test.ts",
    });
    expect(ruleOf("xcodebuild -scheme cmux-unit -configuration Debug test")?.read).toEqual({
      key: "commandRules.testing",
      values: { target: "cmux-unit" },
    });
    expect(ruleOf("xcodebuild -scheme cmux-unit clean")).toBeUndefined();
    expect(ruleOf("until [ -s /tmp/a/review.out ]; do sleep 5; done")?.read).toEqual({
      key: "commandRules.waitingForFile",
      values: { file: "review.out" },
    });
    expect(ruleOf("sleep 1m 30s")?.rule.id).toBe("sleep");
    expect(ruleOf("sleep bad")).toBeUndefined();
    const fb = commandRead(identityT as never, { command: "my-custom-tool /a/b/script.py" });
    expect(fb.label).toBe("my-custom-tool script.py");
    expect(fb.rule).toBeUndefined();
  });
});

describe("perf-wave74: settings/search", () => {
  test("fuzzyWordMatch zero-slice prefix matches original Damerau-Levenshtein semantics", () => {
    const refDamerau1 = (a: string, b: string): boolean => {
      if (Math.abs(a.length - b.length) > 1) return false;
      if (a === b) return true;
      let i = 0;
      while (i < a.length && i < b.length && a[i] === b[i]) i += 1;
      if (a.length === b.length) {
        if (a.slice(i + 1) === b.slice(i + 1)) return true;
        if (i + 1 < a.length && a[i] === b[i + 1] && a[i + 1] === b[i] && a.slice(i + 2) === b.slice(i + 2)) {
          return true;
        }
        return false;
      }
      const longer = a.length > b.length ? a : b;
      const shorter = a.length > b.length ? b : a;
      return longer.slice(i + 1) === shorter.slice(i);
    };
    const refFuzzy = (word: string, term: string): boolean => {
      const m = term.length;
      if (m < 4) return false;
      if (word.length < m - 1) return false;
      if (word.length <= m) return refDamerau1(word, term);
      return refDamerau1(word.slice(0, m), term) || refDamerau1(word.slice(0, m + 1), term);
    };
    const words = [
      "shortcuts",
      "shortcut",
      "notifications",
      "opacity",
      "background",
      "terminal",
      "font",
      "fonts",
      "keybindings",
      "a",
      "abc",
      "abcd",
    ];
    const terms = [
      "shrotcut",
      "shortcut",
      "notificaton",
      "opactiy",
      "backgroud",
      "termianl",
      "font",
      "fnots",
      "keybind",
      "abdc",
      "xyz",
      "zzzzz",
    ];
    for (const w of words) {
      for (const t of terms) {
        expect(fuzzyWordMatch(w, t)).toBe(refFuzzy(w, t));
      }
    }
  });

  test("filterPages exact, synonym, and fuzzy fallback + exactSettingsDestination + modelSettingsMatches", () => {
    const exact = filterPages({ query: "appearance" });
    expect(exact.length).toBeGreaterThan(0);
    expect(exact[0]!.id).toBe("appearance");

    // 1-edit typo fallback hits fuzzy path
    const fuzzy = filterPages({ query: "appearacne" });
    expect(fuzzy.some((c) => c.id === "appearance")).toBe(true);

    expect(exactSettingsDestination("Appearance", false)?.section).toBe("appearance");
    expect(exactSettingsDestination("nonexistent-xyz-999", false)).toBeUndefined();

    const m = modelSettingsMatches("models");
    expect(m.models).toBe(true);
    expect(m.cloud).toBe(true);
    expect(modelSettingsMatches("")).toEqual({ models: false, cloud: false });

    const rows = filterRows({ query: "font", valueOf: () => undefined });
    expect(rows.length).toBeGreaterThan(0);
  });

  test("filterPages handles Object.prototype keys like constructor safely", () => {
    expect(filterPages({ query: "constructor" })).toEqual([]);
    expect(filterPages({ query: "toString" })).toEqual([]);
  });

  test("page, exact-destination, and model-settings caches invalidate when installCatalog runs under same locale", () => {
    const prevStrings = globalThis.__cmuxStrings;
    try {
      // Prime all three caches before installing localized catalog entries.
      installCatalog({ en: {} });
      expect(filterPages({ query: "xuniquedevicestoken" })).toEqual([]);
      expect(exactSettingsDestination("xunique cloud models", false)).toBeUndefined();
      expect(modelSettingsMatches("xuniquepersonalmodels")).toEqual({ models: false, cloud: false });

      // Installing a new English catalog under the same locale must invalidate all three caches.
      installCatalog({
        en: {
          "settingsPage.search.devicesWords": "xuniquedevicestoken",
          "settingsWindow.cloud.models.title": "xunique cloud models",
          "settingsWindow.models.personal.title": "xuniquepersonalmodels",
        },
      });
      expect(filterPages({ query: "xuniquedevicestoken" }).some((c) => c.id === "devices")).toBe(true);
      expect(exactSettingsDestination("xunique cloud models", false)).toEqual({
        section: "cloud",
        card: CLOUD_MODELS_FOCUS,
      });
      expect(modelSettingsMatches("xuniquepersonalmodels")).toEqual({ models: true, cloud: true });
    } finally {
      globalThis.__cmuxStrings = prevStrings;
      installCatalog(prevStrings ?? {});
    }
  });
});

describe("perf-wave74: chief-views/model", () => {
  test("folderName differential fuzz against split/filter/slice", () => {
    const ref = (folder: string | null | undefined): string | undefined => {
      if (!folder) return undefined;
      const parts = folder.replace(/\/+$/, "").split("/").filter(Boolean);
      return parts.slice(-2).join("/") || folder;
    };
    const fixed: Array<string | null | undefined> = [
      undefined,
      null,
      "",
      "/",
      "///",
      "cmux",
      "/cmux",
      "/cmux/",
      "///cmux///",
      "a/b",
      "/a/b/",
      "a//b///c///",
      "/Users/leo/Projects/work-needsyou/cmux",
      "~/Projects/a/b/",
    ];
    for (const f of fixed) {
      expect(folderName(f)).toBe(ref(f));
    }
    const alphabet = ["/", "a", "b", "foo", "bar", "x"];
    let seed = 0x1234567;
    const next = () => {
      seed = (seed * 1664525 + 1013904223) >>> 0;
      return seed;
    };
    for (let i = 0; i < 2000; i += 1) {
      const n = next() % 8;
      let s = "";
      for (let j = 0; j < n; j += 1) s += alphabet[next() % alphabet.length]!;
      expect(folderName(s)).toBe(ref(s));
    }
  });

  test("byMachine caches folded fields safely even when an agent object is mutated", () => {
    const agent = {
      id: "a1",
      name: "alpha",
      title: "Fix Parser",
      state: "working",
      machine: "local",
      task: "Refactor tokenizer",
      folder: "/Users/dev/work/cmux",
      since: 1000,
    } as unknown as ChiefAgent;
    expect(byMachine([agent], "tokenizer")).toHaveLength(1);
    expect(byMachine([agent], "unrelated")).toHaveLength(0);
    // In-place mutation must invalidate cached fields.
    (agent as { title: string }).title = "UniqueNewTitle";
    expect(byMachine([agent], "uniquenewtitle")).toHaveLength(1);
    expect(byMachine([agent], "fix parser")).toHaveLength(0);
  });
});

describe("perf-wave74: home-channels/chiefEditing", () => {
  const baseChief = (): HomeChief =>
    ({
      id: "c1",
      name: "Atlas",
      role: "Reviewer",
      avatar: "a.png",
      personality: "calm",
      instructions: "be thorough",
      tools: ["bash", "read"],
      harnesses: ["claude", "codex"],
      engine: { harness: "claude", model: "claude-sonnet", effort: "medium" },
      selfEdit: ["instructions"],
      locked: false,
      isDefault: false,
      rev: 1,
      createdAt: "2026-01-01T00:00:00Z",
    }) as HomeChief;

  test("revisionChanges handles reorder, comma, slash, and lock edge cases identically", () => {
    const a = baseChief();
    const b = baseChief();
    expect(revisionChanges(a, b)).toEqual([]);
    // Reordered lists are equal multisets
    b.tools = ["read", "bash"];
    expect(revisionChanges(a, b)).toEqual([]);
    // Different element
    b.tools = ["read", "write"];
    expect(revisionChanges(a, b)).toEqual(["tools"]);
    // Adversarial comma & empty-string edge cases: match original `[...x].sort().join()`
    a.tools = ["a,b", "c"];
    b.tools = ["a", "b,c"];
    expect(revisionChanges(a, b)).toEqual([]);
    a.tools = [""];
    b.tools = [];
    expect(revisionChanges(a, b)).toEqual([]);
    expect(revisionChanges(b, a)).toEqual([]);
    a.tools = [""];
    b.tools = ["", ""];
    expect(revisionChanges(a, b)).toEqual(["tools"]);
    a.tools = [","];
    b.tools = ["", ""];
    expect(revisionChanges(a, b)).toEqual([]);
    // Randomized equivalence fuzz against original `[...x].sort().join()` and `join("/")`
    const tokens = ["", ",", "a", "b", "a,b", "b,c", ",,", "x/y", "/", "claude", "codex"];
    let seed = 0x51a7c0de;
    const next = () => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed;
    };
    const randList = () => {
      const len = next() % 5;
      const out: string[] = [];
      for (let k = 0; k < len; k += 1) out.push(tokens[next() % tokens.length]!);
      return out;
    };
    for (let i = 0; i < 1000; i += 1) {
      const r1 = baseChief();
      const r2 = baseChief();
      r1.tools = randList();
      r2.tools = randList();
      r1.harnesses = randList();
      r2.harnesses = randList();
      r1.selfEdit = randList();
      r2.selfEdit = randList();
      r1.engine = {
        harness: tokens[next() % tokens.length]!,
        model: tokens[next() % tokens.length]!,
        effort: tokens[next() % tokens.length]!,
      };
      r2.engine = {
        harness: tokens[next() % tokens.length]!,
        model: tokens[next() % tokens.length]!,
        effort: tokens[next() % tokens.length]!,
      };
      const expected: RevisionField[] = [];
      if ([...r1.tools].sort().join() !== [...r2.tools].sort().join()) expected.push("tools");
      if ([...r1.harnesses].sort().join() !== [...r2.harnesses].sort().join()) expected.push("harnesses");
      if (
        [r1.engine.harness, r1.engine.model, r1.engine.effort].join("/") !==
        [r2.engine.harness, r2.engine.model, r2.engine.effort].join("/")
      ) {
        expected.push("engine");
      }
      if ([...r1.selfEdit].sort().join() !== [...r2.selfEdit].sort().join()) expected.push("selfEdit");
      expect(revisionChanges(r1, r2)).toEqual(expected);
    }
    // Engine slash edge case + locked toggle
    const c = baseChief();
    const d = baseChief();
    const nextEngine = { harness: "codex", model: "gpt-5", effort: "high" };
    d.engine = nextEngine;
    d.locked = true;
    expect(revisionChanges(c, d)).toEqual(["engine", "locked"]);
    expect(engineChange(c, nextEngine)).toEqual({ harness: "codex", model: "gpt-5", effort: "high" });
  });

  test("parseHistory actor filtering and sort order", () => {
    const hist = parseHistory({
      revisions: [
        { rev: 1, at: "t1", actor: "owner", operation: "create", record: { id: "c1" } },
        { rev: 3, at: "t3", actor: "chief-2", operation: "update", record: { id: "c1" } },
        { rev: 2, at: "t2", actor: "terminal", operation: "update", record: { id: "c1" } },
      ],
    });
    expect(hist.map((h) => [h.rev, h.actor])).toEqual([
      [3, "chief-2"],
      [2, ""],
      [1, ""],
    ]);
  });

  test("parseBackends preserves family first-match priority, defaultHarness ordering, and effort sort", () => {
    const catalog = {
      harnesses: [
        {
          id: "first-family",
          name: "First Family",
          brand: "first",
          modelSource: "catalog",
          families: ["shared-fam"],
          defaultModel: "m1",
          models: [
            { id: "m1", name: "Model One", shortName: "M1", efforts: ["high", "low"], defaultEffort: "high" },
            { id: "m-old", name: "Old", shortName: "Old", status: "deprecated", efforts: [] },
          ],
        },
        {
          id: "shared-fam",
          name: "Shared Family",
          brand: "shared",
          modelSource: "catalog",
          families: [],
          defaultModel: "m2",
          models: [{ id: "m2", name: "Model Two", shortName: "M2", efforts: ["medium"] }],
        },
      ],
    } as unknown as ModelCatalog;
    const backends = parseBackends(
      {
        harnesses: {
          defaultHarness: "shared-fam",
          harnesses: {
            "z-harness": { displayName: "Zed", kind: "agent", pickable: true },
            "shared-fam": { displayName: "Shared", kind: "agent", pickable: true },
            chief: { displayName: "Hidden", kind: "agent", pickable: true },
          },
        },
        models: {
          harnesses: [{ harness: "shared-fam", models: [{ id: "org/m1", efforts: ["high", "low", "low"] }] }],
        },
      },
      catalog,
    );
    expect(backends.map((b) => b.id)).toEqual(["shared-fam", "z-harness"]);
    // First-match priority: `first-family` matches `shared-fam` via `families` before entry 1's `id`.
    expect(backends[0]!.models[0]!.name).toBe("M1");
    expect(backends[0]!.models[0]!.efforts).toEqual(["low", "high"]);
    expect(backends[0]!.models[0]!.defaultEffort).toBe("high");
  });
});
