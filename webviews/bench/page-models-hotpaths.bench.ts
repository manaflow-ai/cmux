/// <reference types="bun" />
// l10n-allow-file: bench output labels, not shipped UI.
//
// Deterministic pure-Bun micro-suite measuring Wave 24A interactive page table/list model hot paths:
//   1. keybindings.sort             sortBindings() over 1,000 realistic shortcuts
//   2. keybindings.filter_text      filterBindings() across a 6-keystroke search burst (1,000 rows)
//   3. keybindings.filter_key       filterBindings() with keyFilter prefix/exact over 1,000 rows
//   4. keybindings.keep_unchanged   keepUnchanged() re-sync of 1,000 bindings (98% unchanged)
//   5. task_manager.sort_name       sortRows() by executable name over 2,000 processes
//   6. task_manager.sort_cpu        sortRows() by CPU over 2,000 processes
//   7. task_manager.kept_rows       keptRows() per-second snapshot diff over 2,000 processes
//   8. stash.match_groups           matchGroups() across a 6-keystroke search burst (300 groups / 1,800 rows)
//   9. forum.search_keystrokes      7-keystroke search + selection lookup over 2,000 threads
//
// Run on the CI fleet:
//   cd webviews && cmux-ci test -- "bun bench/page-models-hotpaths.bench.ts"
// Or pass a source root for exact before/after A/B on the same host:
//   bun bench/page-models-hotpaths.bench.ts [SRC_ROOT]

import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import { resolve } from "node:path";

if (process.argv[2] === "--ab") {
  const beforeDir = resolve(process.argv[3]!);
  const afterDir = resolve(process.argv[4] ?? `${import.meta.dir}/../src`);
  const rounds = Number(process.env.ROUNDS ?? 7);
  const beforeRuns: Record<string, number[]> = {};
  const afterRuns: Record<string, number[]> = {};
  const beforeChk: Record<string, number> = {};
  const afterChk: Record<string, number> = {};
  const runOne = (dir: string) => {
    const out = execFileSync("bun", [import.meta.filename, dir], {
      env: { ...process.env, ROUNDS: "1", JSON_OUT: "1" },
      encoding: "utf8",
    });
    return JSON.parse(out.trim()) as Record<string, { p50: number; checksum: number }>;
  };
  for (let r = 0; r < rounds; r += 1) {
    const order = (r & 1) === 0 ? (["before", "after"] as const) : (["after", "before"] as const);
    for (const side of order) {
      const res = runOne(side === "before" ? beforeDir : afterDir);
      for (const [k, v] of Object.entries(res)) {
        if (side === "before") {
          (beforeRuns[k] ??= []).push(v.p50);
          beforeChk[k] = v.checksum;
        } else {
          (afterRuns[k] ??= []).push(v.p50);
          afterChk[k] = v.checksum;
        }
      }
    }
  }
  const p50 = (xs: number[]) => [...xs].sort((a, b) => a - b)[Math.floor(xs.length / 2)]!;
  console.log(`=== INTERLEAVED PAIRED BEFORE vs AFTER (${rounds} counterbalanced rounds) ===`);
  let mismatch = 0;
  for (const k of Object.keys(beforeRuns)) {
    const b = p50(beforeRuns[k]!);
    const a = p50(afterRuns[k]!);
    const ratio = b / a;
    const ok = beforeChk[k] === afterChk[k];
    if (!ok) mismatch += 1;
    console.log(
      `${k.padEnd(28)} before=${b.toFixed(2).padStart(7)}ms  after=${a.toFixed(2).padStart(7)}ms  speedup=${ratio.toFixed(2).padStart(6)}x  chk=${ok ? "MATCH" : "MISMATCH"} (${beforeChk[k]})`,
    );
  }
  process.exit(mismatch > 0 ? 1 : 0);
}
import type { ForumThread } from "../src/pages/forum/types";
import type { Binding, BindingSource } from "../src/pages/keybindings/types";
import type { StashGroup, StashMember } from "../src/pages/stash/types";
import type { TaskManagerRow } from "../src/pages/task-manager/types";

const srcRoot = resolve(process.argv[2] ?? `${import.meta.dir}/../src`);
const kbMod = await import(`${srcRoot}/pages/keybindings/model.ts`);
const tmMod = await import(`${srcRoot}/pages/task-manager/model.ts`);
const stashMod = await import(`${srcRoot}/pages/stash/model.ts`);

const forumModelPath = `${srcRoot}/pages/forum/model.ts`;
let filterForum: (threads: readonly ForumThread[], space: string | null, query: string) => ForumThread[];
let findForum: (threads: readonly ForumThread[], number: number | null) => ForumThread | null;
if (existsSync(forumModelPath)) {
  const forumMod = await import(forumModelPath);
  filterForum = forumMod.filterForumThreads;
  findForum = forumMod.findForumThread;
} else {
  const matches = (thread: ForumThread, query: string): boolean => {
    const q = query.trim().toLowerCase();
    if (!q) return true;
    return thread.title.toLowerCase().includes(q) || thread.body.toLowerCase().includes(q);
  };
  filterForum = (threads, space, query) =>
    threads
      .filter((thread) => (space ? thread.space === space : true) && matches(thread, query))
      .sort((a, b) => b.updated_at - a.updated_at);
  findForum = (threads, num) => (num === null ? null : (threads.find((t) => t.number === num) ?? null));
}

// ---------- Fixtures ----------

function buildBindings(n: number): Binding[] {
  const sources: BindingSource[] = ["default", "app", "user", "ghostty", "ghostty-fallback"];
  const verbs = ["Open", "Close", "Toggle", "Focus", "Split", "Move", "Select", "Rename", "Find", "Show"];
  const nouns = [
    "Tab",
    "Pane",
    "Workspace",
    "Terminal",
    "Browser",
    "Sidebar",
    "Palette",
    "History",
    "Settings",
    "Window",
  ];
  const prefixes = ["tab.", "pane.", "workspace.", "browser.", "terminal.", "agent.", "palette.", "window."];
  const mods = ["cmd+", "ctrl+", "cmd+shift+", "ctrl+alt+", "cmd+opt+"];
  const keys = ["k", "p", "t", "w", "f", "s", "r", "1", "2", "enter"];
  const out: Binding[] = [];
  for (let i = 0; i < n; i += 1) {
    const verb = verbs[i % verbs.length]!;
    const noun = nouns[(i * 7) % nouns.length]!;
    const suffix = i % 9 === 0 ? "…" : i % 13 === 0 ? "..." : "";
    const k1 = `${mods[i % mods.length]}${keys[(i * 3) % keys.length]}`;
    const k = i % 4 === 0 ? `${k1} ${keys[(i * 5) % keys.length]}` : k1;
    out.push({
      id: i,
      key: k,
      display: i % 4 === 0 ? "⌃K S" : "⌘K",
      command: `${prefixes[i % prefixes.length]}${verb.toLowerCase()}${noun}${i}`,
      title: `${verb} ${noun} ${i % 40}${suffix}`,
      when: i % 3 === 0 ? "terminalFocus" : i % 3 === 1 ? "editorFocus" : null,
      source: sources[i % sources.length]!,
      conflicts: i % 25 === 0 ? [(i + 1) % n] : [],
      ...(i % 50 === 0 ? { removed: true } : {}),
    });
  }
  return out;
}

function buildTaskManagerRows(n: number, revision: number): TaskManagerRow[] {
  const names = ["zsh", "node", "cmux", "Chrome Helper", "bun", "rust-analyzer", "git", "python3"];
  const out: TaskManagerRow[] = [];
  for (let i = 0; i < n; i += 1) {
    const changed = i % 10 === 0;
    const rev = changed ? revision : 1;
    const cpu = ((i * 37 + rev * 11) % 997) / 10;
    const memoryBytes = (i * 7919 + rev * 104729) % 2_000_000_000;
    out.push({
      id: `local:${10_000 + i}`,
      host: "local",
      pid: 10_000 + i,
      task: `Terminal tab ${i} · ${names[i % names.length]}`,
      name: names[i % names.length]!,
      cpu,
      cpuText: `${cpu.toFixed(1)}%`,
      memoryBytes,
      memoryText: `${(memoryBytes / 1_048_576).toFixed(1)} MB`,
      refusal: i % 5 === 0 ? "A daemon" : null,
    });
  }
  return out;
}

function buildStashGroups(groupCount: number, membersPerGroup: number): StashGroup[] {
  const domains = [
    "github.com",
    "developer.mozilla.org",
    "docs.rs",
    "linear.app",
    "news.ycombinator.com",
    "example.com",
  ];
  const topics = ["Sidebar", "Keybindings", "Renderer", "Networking", "Parser", "Compiler", "Snapshot", "Workspace"];
  const groups: StashGroup[] = [];
  for (let g = 0; g < groupCount; g += 1) {
    const members: StashMember[] = [];
    const count = g % 3 === 0 ? 1 : membersPerGroup;
    for (let m = 0; m < count; m += 1) {
      const idx = g * membersPerGroup + m;
      if (m === count - 1 && count > 1) {
        members.push({
          id: `m-${g}-${m}`,
          kind: "workspace",
          name: `${topics[idx % topics.length]} Workspace ${g}`,
          tabs: [
            {
              title: `${topics[(idx + 1) % topics.length]} PR #${idx}`,
              url: `https://${domains[idx % domains.length]}/pr/${idx}`,
            },
            { title: `Review Notes ${idx}`, url: `https://${domains[(idx + 2) % domains.length]}/notes/${idx}` },
          ],
        });
      } else {
        members.push({
          id: `m-${g}-${m}`,
          kind: "tab",
          title: `${topics[idx % topics.length]} Guide ${idx}`,
          url: `https://${domains[idx % domains.length]}/docs/${topics[idx % topics.length]!.toLowerCase()}/${idx}`,
        });
      }
    }
    groups.push({
      id: `g-${g}`,
      name: g % 4 === 0 ? `Sprint ${g} — ${topics[g % topics.length]}` : undefined,
      created_at_ms: 1_700_000_000_000 - g * 60_000,
      members,
    });
  }
  return groups;
}

function buildForumThreads(n: number): ForumThread[] {
  const words = [
    "linker",
    "sidebar",
    "theme",
    "settings",
    "drag",
    "toolchain",
    "review",
    "handbook",
    "cache",
    "socket",
  ];
  const spaces = ["general", "perf", "design", "infra", "release"];
  const kinds = ["question", "finding", "article", "page"] as const;
  const states = ["open", "answered", "closed"] as const;
  const bodyPad =
    "Profiling trace captured across 240 frames under synthetic load; layout, paint, and compositor timings remained bounded after removing per-keystroke allocations and sorting redundant slices. ";
  return Array.from({ length: n }, (_, index) => ({
    number: n - index,
    title: `The ${words[index % words.length]} ${words[(index * 7) % words.length]} issue number ${index}`,
    body: `Measured on build-${index % 8}: the ${words[(index * 3) % words.length]} path takes ${index % 90} ms. ${bodyPad}${bodyPad}`,
    state: states[index % 3]!,
    kind: kinds[index % 4]!,
    labels: [],
    author: {
      kind: index % 2 ? "agent" : "person",
      id: `u${index % 20}`,
      name: `Author ${index % 20}`,
      badge: "Agent",
    },
    space: spaces[index % spaces.length]!,
    updated_at: 1_700_000_000_000 - ((index * 17) % n) * 60_000,
    comments: index % 12,
    created_at: 1_699_000_000_000,
  }));
}

const kbRaw = buildBindings(1000);
const kbSorted = kbMod.sortBindings(kbRaw);
const kbNext = kbSorted.map((b: Binding, idx: number) => ({
  ...b,
  id: idx + 10_000,
  conflicts: b.conflicts.map((c: number) => (c % kbSorted.length) + 10_000),
  title: idx % 50 === 0 ? `${b.title} (edited)` : b.title,
}));

const tmPrev = buildTaskManagerRows(2000, 1);
const tmNext = buildTaskManagerRows(2000, 2);

const stashGroups = buildStashGroups(300, 8);

const forumThreads = buildForumThreads(2000);

const kbBurst = ["s", "si", "sid", "side", "sideb", "sideba"];
const stashBurst = ["s", "si", "sid", "side", "sideb", "sideba"];
const forumBurst = ["s", "si", "sid", "side", "sideb", "sideba", "sidebar"];

interface CaseDef {
  name: string;
  iters: number;
  run: () => number;
}

const cases: CaseDef[] = [
  {
    name: "keybindings.sort",
    iters: 15,
    run: () => {
      let sum = 0;
      for (let i = 0; i < 15; i += 1) {
        const res = kbMod.sortBindings(kbRaw);
        sum = (sum + res.length + res[0]!.id + res[res.length - 1]!.id) | 0;
      }
      return sum;
    },
  },
  {
    name: "keybindings.filter_text",
    iters: 10,
    run: () => {
      let sum = 0;
      for (let i = 0; i < 10; i += 1) {
        for (const q of kbBurst) {
          const res = kbMod.filterBindings(kbSorted, { text: q, conflictsOnly: false, filter: "all" });
          sum = (sum + res.length) | 0;
        }
      }
      return sum;
    },
  },
  {
    name: "keybindings.filter_key",
    iters: 25,
    run: () => {
      let sum = 0;
      for (let i = 0; i < 25; i += 1) {
        const a = kbMod.filterBindings(kbSorted, {
          text: "",
          conflictsOnly: false,
          keyFilter: { key: "cmd+k", exact: false },
        });
        const b = kbMod.filterBindings(kbSorted, {
          text: "",
          conflictsOnly: false,
          keyFilter: { key: "ctrl+k s", exact: true },
        });
        sum = (sum + a.length + b.length) | 0;
      }
      return sum;
    },
  },
  {
    name: "keybindings.keep_unchanged",
    iters: 25,
    run: () => {
      let sum = 0;
      for (let i = 0; i < 25; i += 1) {
        const res = kbMod.keepUnchanged(kbSorted, kbNext);
        sum = (sum + res.length + res[0]!.id) | 0;
      }
      return sum;
    },
  },
  {
    name: "task_manager.sort_name",
    iters: 15,
    run: () => {
      let sum = 0;
      for (let i = 0; i < 15; i += 1) {
        const res = tmMod.sortRows(tmPrev, { key: "name", ascending: (i & 1) === 0 });
        sum = (sum + res.length + res[0]!.pid + res[res.length - 1]!.pid) | 0;
      }
      return sum;
    },
  },
  {
    name: "task_manager.sort_cpu",
    iters: 40,
    run: () => {
      let sum = 0;
      for (let i = 0; i < 40; i += 1) {
        const res = tmMod.sortRows(tmPrev, { key: "cpu", ascending: (i & 1) === 0 });
        sum = (sum + res.length + res[0]!.pid + res[res.length - 1]!.pid) | 0;
      }
      return sum;
    },
  },
  {
    name: "task_manager.kept_rows",
    iters: 40,
    run: () => {
      let sum = 0;
      for (let i = 0; i < 40; i += 1) {
        const res = tmMod.keptRows(tmPrev, tmNext);
        sum = (sum + res.length + (res[1] === tmPrev[1] ? 1 : 0)) | 0;
      }
      return sum;
    },
  },
  {
    name: "stash.match_groups",
    iters: 10,
    run: () => {
      let sum = 0;
      for (let i = 0; i < 10; i += 1) {
        for (const q of stashBurst) {
          const res = stashMod.matchGroups(stashGroups, q);
          sum = (sum + res.length) | 0;
        }
      }
      return sum;
    },
  },
  {
    name: "forum.search_keystrokes",
    iters: 10,
    run: () => {
      let sum = 0;
      for (let i = 0; i < 10; i += 1) {
        for (const q of forumBurst) {
          const res = filterForum(forumThreads, null, q);
          const open = findForum(forumThreads, 1500);
          sum = (sum + res.length + (open?.number ?? 0)) | 0;
        }
      }
      return sum;
    },
  },
];

// Warmup
for (const c of cases) c.run();

const ROUNDS = Number(process.env.ROUNDS ?? 7);
const results: Record<string, { p50: number; min: number; max: number; checksum: number }> = {};

for (const c of cases) {
  const times: number[] = [];
  let checksum = 0;
  for (let r = 0; r < ROUNDS; r += 1) {
    const t0 = performance.now();
    checksum = c.run();
    times.push(performance.now() - t0);
  }
  times.sort((a, b) => a - b);
  results[c.name] = {
    p50: times[Math.floor(times.length / 2)]!,
    min: times[0]!,
    max: times[times.length - 1]!,
    checksum,
  };
}

if (process.env.JSON_OUT === "1") {
  console.log(JSON.stringify(results));
} else {
  for (const [name, stat] of Object.entries(results)) {
    console.log(
      `${name.padEnd(28)} p50=${stat.p50.toFixed(2).padStart(7)}ms  min=${stat.min.toFixed(2).padStart(7)}ms  max=${stat.max.toFixed(2).padStart(7)}ms  chk=${stat.checksum}`,
    );
  }
}
