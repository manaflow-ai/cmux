// scripts/cmux-next/check-web-literals.mjs: the check that shipped web UI shows no English a catalog does not
// translate. Each case is a shape that reached a Japanese or Chinese app in English (2026-12-07), or one that must
// keep passing (catalog reads, product and model names, marked non-interface text).
import { expect, setDefaultTimeout, test } from "bun:test";
import { findingsIn } from "../../scripts/cmux-next/check-web-literals.mjs";

// The first keyed lookup reads every catalog (45 MB) once; a cold disk takes seconds.
setDefaultTimeout(60_000);

type Finding = { file: string; line: number; kind: string; text: string };
const scan = (source: string): Finding[] => findingsIn("webviews/src/pages/demo/Demo.tsx", source);
const kinds = (source: string) => scan(source).map((f) => `${f.kind}: ${f.text}`);

test("JSX text, a user-facing attribute and a prose literal are each reported", () => {
  expect(kinds(`export const A = () => <div>Local storage</div>;`)).toEqual(["jsx text: Local storage"]);
  expect(kinds(`export const B = () => <input placeholder="Type a question, command, or URL" />;`)).toEqual([
    "placeholder=: Type a question, command, or URL",
  ]);
  expect(kinds(`export const summary = "Manage archived workspaces, worktree cleanup and build caches.";`)).toEqual([
    "prose: Manage archived workspaces, worktree cleanup and build caches.",
  ]);
  expect(kinds(`export const manage = "Manage…";`)).toEqual(["prose: Manage…"]);
});

test("text read through a catalog passes", () => {
  expect(scan(`export const A = () => <div>{t("settingsPage.localStorage.title")}</div>;`)).toEqual([]);
  expect(scan(`export const B = () => <input placeholder={t("composer.placeholder")} />;`)).toEqual([]);
});

test("product, brand and model names pass; UI words around them do not", () => {
  expect(
    scan(`export const names = ["Claude Code", "Gemini 4 Neon", "Claude Opus 5.5", "Codex", "Kimi Code"];`),
  ).toEqual([]);
  expect(kinds(`export const label = "Sign in to Claude Code";`)).toEqual(["prose: Sign in to Claude Code"]);
});

test("a marked literal passes only with a reason, and a marked declaration is exempt whole", () => {
  expect(scan(`export const prompt = "Summarize the diff"; // l10n-exempt: a prompt sent to the agent`)).toEqual([]);
  expect(kinds(`export const prompt = "Summarize the diff"; // l10n-exempt:`)).toEqual(["prose: Summarize the diff"]);
  const block = [
    "// l10n-exempt: a replica of the terminal's English banner,",
    "// drawn one glyph per cell.",
    "const BANNER = [",
    '  { key: "⌘N", label: "New Workspace" },',
    '  { key: "⌘T", label: "New Surface" },',
    "];",
  ].join("\n");
  expect(scan(block)).toEqual([]);
  expect(kinds(block.split("\n").slice(2).join("\n"))).toEqual(["prose: New Workspace", "prose: New Surface"]);
});

test("English beside a catalog key passes only when that key translates it", () => {
  // settings.group.densityMotion is in CmuxNextSettings' catalog with every language.
  expect(scan(`export const m = { title: "Density and Motion", key: "settings.group.densityMotion" };`)).toEqual([]);
  expect(kinds(`export const m = { title: "Density and Speed", key: "settings.group.densityMotion" };`)).toEqual([
    'keyed fallback: Density and Speed (key settings.group.densityMotion reads "Density and Motion" in English, not "Density and Speed")',
  ]);
  expect(kinds(`export const m = { title: "Window Shadows", key: "settings.group.noSuchKeyAnywhere" };`)).toEqual([
    "keyed fallback: Window Shadows (key settings.group.noSuchKeyAnywhere is in no catalog)",
  ]);
});

test("a focus route's reason is a log line, not interface text", () => {
  expect(scan(`focusRoute(node, "person", "Escape from Settings search to the current sidebar link");`)).toEqual([]);
});
