// l10n-allow-file: test fixture replies, not shipped UI.
// The four replies Leo showed on 2026-12-09, read the way a chat draws them: githubReferences (the
// reply's prose, githubRefsStore.ts's Rust scan) and resolveBare (BareReferenceChip's chat evidence).
import { beforeEach, expect, test } from "bun:test";
import { githubReferences } from "../src/githubReferences";
import {
  chatCacheStats,
  chatVersion,
  forgetChat,
  forgetScans,
  inRepoRange,
  MAX_CHATS,
  MAX_SCANNED_CHARS,
  MAX_SCANNED_ENTRIES,
  MAX_SCANNED_ENTRY_CHARS,
  observeText,
  observeTexts,
  rememberRepository,
  resetGithubRefs,
  resolveBare,
  scanReferences,
  scannedCacheStats,
  setChatFolder,
} from "../src/githubRefsStore";

const NONE = "-/-";
const seen = (...repos: string[]) =>
  observeText("elsewhere", repos.map((repo) => `https://github.com/${repo}`).join(" "));

/** What a chat draws for `text`: each reference's text and address, a bare one by the chat's evidence. */
function drawn(chat: string, text: string): [string, string][] {
  return githubReferences(text, NONE, "pull", true).flatMap((ref) => {
    if (ref.bare === undefined) return [[ref.text, ref.href] as [string, string]];
    const repo = resolveBare(chat, ref.bare);
    return repo ? [[ref.text, `https://github.com/${repo}/pull/${ref.bare}`] as [string, string]] : [];
  });
}
const pr = (repo: string, number: number) => `https://github.com/manaflow-ai/${repo}/pull/${number}`;

beforeEach(() => {
  globalThis.localStorage?.clear();
  resetGithubRefs();
  seen("manaflow-ai/cmux", "manaflow-ai/cmuxterm-hq", "manaflow-ai/cmux-infra", "manaflow-ai/cmux-ci");
});

test('"this was erroneously marked hq instead of infra"', () => {
  setChatFolder("coord", "manaflow-ai/cmuxterm-hq");
  expect(
    drawn("coord", "Stuck: cmux#78652 (open, approved, all checks green), cmux#78659, and cmux-infra #3580 and #3095."),
  ).toEqual([
    ["cmux#78652", pr("cmux", 78652)],
    ["cmux#78659", pr("cmux", 78659)],
    ["cmux-infra #3580", pr("cmux-infra", 3580)],
    ["#3095", pr("cmux-infra", 3095)],
  ]);
});

test('"idk if we\'ve fixed link guessing yet": hq#N links by the name seen', () => {
  expect(drawn("c", "…merged, hq#52828 and cmuxterm-hq#52330.")).toEqual([
    ["hq#52828", pr("cmuxterm-hq", 52828)],
    ["cmuxterm-hq#52330", pr("cmuxterm-hq", 52330)],
  ]);
});

test("the table: cmux-ci, cmux-infra and hq numbers link", () => {
  expect(drawn("c", "| cmux-ci#899 | cmux-infra#3699 | cmux-ci#900 | hq#52826 | cmux#78440 |")).toEqual([
    ["cmux-ci#899", pr("cmux-ci", 899)],
    ["cmux-infra#3699", pr("cmux-infra", 3699)],
    ["cmux-ci#900", pr("cmux-ci", 900)],
    ["hq#52826", pr("cmuxterm-hq", 52826)],
    ["cmux#78440", pr("cmux", 78440)],
  ]);
});

test('"like this became cmux instead of cmuxterm-hq": only the chat\'s evidence binds a bare #N', () => {
  const reply =
    "six open PRs already in the land queue cover the rest: #52790, #52509, #52867, #52822, #52773 and #52290.";
  observeText("other", "cmux#52790 and https://github.com/manaflow-ai/cmux/pull/52822");
  expect(drawn("coord", reply)).toEqual([]);
  observeText("coord", "hq main Skills red: hq#52790, hq#52509, https://github.com/manaflow-ai/cmuxterm-hq/pull/52822");
  expect(drawn("coord", reply).map(([text, href]) => `${text} ${href}`)).toEqual([
    `#52790 ${pr("cmuxterm-hq", 52790)}`,
    `#52509 ${pr("cmuxterm-hq", 52509)}`,
    `#52822 ${pr("cmuxterm-hq", 52822)}`,
  ]);
});

test("bare #1/#2 never inherit an earlier PR's repo across prose or huge magnitude drops", () => {
  expect(drawn("scratch", "PR cmux#87149: Fix #1 and #2")).toEqual([["cmux#87149", pr("cmux", 87149)]]);
  expect(drawn("scratch", "cmux#87149 (all 7 helpers: #2 cgroup-freeze, #3 home/exec)")).toEqual([
    ["cmux#87149", pr("cmux", 87149)],
  ]);
  expect(drawn("scratch", "cmux#87149, #1, #2")).toEqual([["cmux#87149", pr("cmux", 87149)]]);
  // Legitimate sibling lists keep linking.
  expect(drawn("scratch", "cmux#78652, #78659, and #78660")).toEqual([
    ["cmux#78652", pr("cmux", 78652)],
    ["#78659", pr("cmux", 78659)],
    ["#78660", pr("cmux", 78660)],
  ]);
});

test("a brand-new chat in a large repo leaves bare #1/#2 as text once the repo's PR scale is known", () => {
  observeText("earlier", "Merged manaflow-ai/cmux#87149");
  expect(inRepoRange("manaflow-ai/cmux", 1)).toBe(false);
  expect(inRepoRange("manaflow-ai/cmux", 2)).toBe(false);
  expect(inRepoRange("manaflow-ai/cmux", 87150)).toBe(true);
  setChatFolder("fresh", "manaflow-ai/cmux");
  expect(drawn("fresh", "Option #1 and #2; #87150 is ready.")).toEqual([["#87150", pr("cmux", 87150)]]);
  // Without a GitHub folder, bare #1/#2 stay plain text.
  expect(drawn("no-folder", "Option #1 and #2")).toEqual([]);
});

test("scanReferences caps total UTF-16 chars under streaming-delta growth with O(1) LRU", () => {
  const hot = "hot reply mentioning manaflow-ai/cmux#42";
  const hotFirst = scanReferences(hot);
  let streaming = "Streaming update on #100: ";
  const chunk = "a".repeat(160);
  for (let i = 0; i < 400; i += 1) {
    streaming += chunk;
    const refs = scanReferences(streaming);
    expect(refs.length).toBe(1);
    expect(refs[0]?.number).toBe(100);
    if (i % 25 === 0) expect(scanReferences(hot)).toBe(hotFirst);
    const stats = scannedCacheStats();
    expect(stats.entries).toBeLessThanOrEqual(MAX_SCANNED_ENTRIES);
    expect(stats.chars).toBeLessThanOrEqual(MAX_SCANNED_CHARS);
  }
  expect(scanReferences(hot)).toBe(hotFirst);
  expect(scannedCacheStats().entries).toBeGreaterThan(10);
});

test("scanReferences caps entry count at MAX_SCANNED_ENTRIES", () => {
  const total = MAX_SCANNED_ENTRIES + 250;
  for (let i = 1; i <= total; i += 1) {
    const refs = scanReferences(`fix #${i}`);
    expect(refs[0]?.number).toBe(i);
  }
  const stats = scannedCacheStats();
  expect(stats.entries).toBe(MAX_SCANNED_ENTRIES);
  expect(stats.chars).toBeLessThanOrEqual(MAX_SCANNED_CHARS);
});

test("scanReferences bypasses cache for oversized strings without evicting the working set", () => {
  const hot = "keep me cached #7";
  const hotRefs = scanReferences(hot);
  const before = scannedCacheStats();

  const huge = `${"x".repeat(MAX_SCANNED_ENTRY_CHARS + 128)} see manaflow-ai/cmux#999`;
  const hugeRefs = scanReferences(huge);
  expect(hugeRefs.length).toBe(1);
  expect(hugeRefs[0]?.number).toBe(999);
  expect(hugeRefs[0]?.repository).toBe("manaflow-ai/cmux");

  expect(scannedCacheStats()).toEqual(before);
  expect(scanReferences(hot)).toBe(hotRefs);
});

test("scanReferences LRU matches uncached WASM scans across repo additions", () => {
  let seed = 0x51a7_c0de;
  const next = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed;
  };
  const samples: string[] = [];
  for (let i = 0; i < 160; i += 1) {
    const kind = next() % 6;
    const n = (next() % 50_000) + 1;
    const pad = "p".repeat((next() % 12) * 512);
    if (kind === 0) samples.push(`${pad} #${n} and #${n + 1}`);
    else if (kind === 1) samples.push(`${pad} acme/tools#${n}`);
    else if (kind === 2) samples.push(`${pad} tools #${n}`);
    else if (kind === 3) samples.push(`${pad} ## heading without refs`);
    else if (kind === 4) samples.push(`${"z".repeat(MAX_SCANNED_ENTRY_CHARS + 32)} #${n}`);
    else samples.push(`plain text without hash ${i}`);
  }
  for (let step = 0; step < 200; step += 1) {
    if (step === 100) rememberRepository("acme/tools");
    const text = samples[next() % samples.length]!;
    const cached = scanReferences(text);
    const stats = scannedCacheStats();
    expect(stats.entries).toBeLessThanOrEqual(MAX_SCANNED_ENTRIES);
    expect(stats.chars).toBeLessThanOrEqual(MAX_SCANNED_CHARS);
    if (step % 20 === 0) {
      forgetScans();
      expect(scanReferences(text)).toEqual(cached);
    }
  }
});

test("per-chat store bounds tracked chats and recycles WASM slots in LRU order without leaking state", () => {
  setChatFolder("hot-chat", "manaflow-ai/cmuxterm-hq");
  observeText("hot-chat", "hq#52790", 1);

  setChatFolder("cold-chat", "manaflow-ai/cmux-infra");
  observeText("cold-chat", "cmux-infra#3580", 1);

  // Fill past MAX_CHATS while periodically touching hot-chat so cold-chat is evicted and recycled.
  for (let i = 0; i < MAX_CHATS + 80; i += 1) {
    const chat = `chat-${i}`;
    setChatFolder(chat, "manaflow-ai/cmux");
    observeText(chat, `manaflow-ai/cmux#${80_000 + i}`, 1);
    if (i % 16 === 0) {
      expect(resolveBare("hot-chat", 52790)).toBe("manaflow-ai/cmuxterm-hq");
    }
  }

  const stats = chatCacheStats();
  expect(stats.chats).toBe(MAX_CHATS);
  expect(stats.wasmSlots).toBe(MAX_CHATS);

  // Hot chat survived LRU eviction; cold chat was evicted and its evidence/folder did not leak.
  expect(resolveBare("hot-chat", 52790)).toBe("manaflow-ai/cmuxterm-hq");
  expect(resolveBare("cold-chat", 3580)).toBeUndefined();
  expect(resolveBare(`chat-${MAX_CHATS + 79}`, 3580)).toBeUndefined();

  // Read-only / no-op calls on unknown chats must not allocate slots or evict live chats.
  expect(resolveBare("never-seen", 52790)).toBeUndefined();
  expect(chatVersion("never-seen")).toBe(0);
  forgetChat("never-seen");
  setChatFolder("never-seen", undefined);
  expect(observeTexts("never-seen", [[1, "plain prose without refs"]])).toBe(0);
  expect(chatCacheStats()).toEqual(stats);
  expect(resolveBare("hot-chat", 52790)).toBe("manaflow-ai/cmuxterm-hq");

  // Re-opening a previously evicted chat in a recycled slot has no stale folder or prior evidence.
  observeText("cold-chat", "cmux-ci#900", 1);
  expect(resolveBare("cold-chat", 900)).toBe("manaflow-ai/cmux-ci");
  expect(resolveBare("cold-chat", 3580)).toBeUndefined();
  expect(resolveBare("cold-chat", 99_999)).toBeUndefined();
  setChatFolder("cold-chat", "manaflow-ai/cmux-ci");
  expect(resolveBare("cold-chat", 3580)).toBe("manaflow-ai/cmux-ci");
  expect(chatCacheStats()).toEqual({ chats: MAX_CHATS, wasmSlots: MAX_CHATS });
});
