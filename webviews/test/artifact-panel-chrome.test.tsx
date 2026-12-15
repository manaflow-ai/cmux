// Artifact Viewer chrome (version badge, Reload, Markdown Outline rail, ⋮ Action Menu with Copy /
// Copy Path / Export Artifact / Export as PDF / Share) and Session Artifact Shelf tests.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  customElements: dom.window.customElements,
  MutationObserver: dom.window.MutationObserver,
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  addEventListener: dom.window.addEventListener.bind(dom.window),
  removeEventListener: dom.window.removeEventListener.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|PointerEvent|MouseEvent)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
const window = dom.window;
const host = window.document.getElementById("root")!;
let root: Root | undefined;

afterAll(async () => {
  act(() => root?.unmount());
  await teardownDom(saved, { scope });
});

const button = (label: string) =>
  [...window.document.querySelectorAll("button")].find(
    (el) => el.getAttribute("aria-label") === label || el.textContent?.trim() === label,
  );

test("extractMarkdownOutline extracts h1..h4 headings and ignores code fences", async () => {
  const { extractMarkdownOutline } = await import("../src/agent-session/acpmux/conversation/artifactOutline");
  const md = [
    "# Architecture Overview",
    "",
    "```bash",
    "# comment inside code fence",
    "echo hi",
    "```",
    "",
    "## Storage Layer",
    "### Atomic Blobs",
    "## Storage Layer",
    "#### Deep Detail",
  ].join("\n");

  const headings = extractMarkdownOutline(md);
  expect(headings.map((h) => [h.level, h.text, h.id])).toEqual([
    [1, "Architecture Overview", "architecture-overview"],
    [2, "Storage Layer", "storage-layer"],
    [3, "Atomic Blobs", "atomic-blobs"],
    [2, "Storage Layer", "storage-layer-2"],
    [4, "Deep Detail", "deep-detail"],
  ]);
});

test("buildInertPrintDocument strips outbound links and neutralizes scripted HTML for PDF export", async () => {
  const { buildInertPrintDocument } = await import("../src/agent-session/acpmux/conversation/artifactOutline");
  const passive = buildInertPrintDocument(
    {
      kind: "html",
      lang: "html",
      code: '<html><body><h1>Chart</h1><a href="https://evil.test">Link</a></body></html>',
    },
    "Chart",
  );
  expect(passive).toContain("<h1>Chart</h1>");
  expect(passive).toContain("href=#");
  expect(passive).not.toContain(' href="https://evil.test"');

  const scripted = buildInertPrintDocument(
    {
      kind: "html",
      lang: "html",
      code: '<html><body><h1>Chart</h1><script>alert("xss")</script></body></html>',
    },
    "Chart",
  );
  expect(scripted).not.toContain("<script");
  expect(scripted).toContain("script-src 'none'");
});

test("ArtifactPanel renders version badge, Reload, Markdown Outline rail, and action menu items", async () => {
  const { createRoot } = await import("react-dom/client");
  const { ArtifactPanel } = await import("../src/agent-session/acpmux/conversation/ArtifactPanel");

  const copied: string[] = [];
  const pdfCalls: [string, string][] = [];
  const shareCalls: string[] = [];
  Object.defineProperty(window.navigator, "clipboard", {
    configurable: true,
    value: { writeText: async (text: string) => void copied.push(text) },
  });

  const md = "# Release Plan\n\n## Milestones\n\n### Phase 1\n\nDetails here.";
  act(() => root?.unmount());
  root = createRoot(host);
  act(() =>
    root!.render(
      <ArtifactPanel
        artifact={{
          kind: "markdown",
          lang: "markdown",
          code: md,
          path: "/Users/demo/.acpmux/artifacts/items/release/meta.json",
        }}
        versions={[
          { kind: "markdown", lang: "markdown", code: "# Release Plan\n\nDraft v1" },
          {
            kind: "markdown",
            lang: "markdown",
            code: md,
            path: "/Users/demo/.acpmux/artifacts/items/release/meta.json",
          },
        ]}
        onClose={() => {}}
        onExportPdf={(inertHtml, name) => {
          pdfCalls.push([inertHtml, name]);
        }}
        onShare={(_artifact, title) => {
          shareCalls.push(title);
        }}
      />,
    ),
  );

  // Version badge shows v2 for second revision
  expect(host.querySelector(".acpmux-artifact-version-badge")?.textContent).toBe("v2");

  // Reload button exists
  expect(button("Reload preview")).toBeDefined();
  act(() => button("Reload preview")!.click());

  // Outline toggle opens the Markdown TOC rail
  const outlineBtn = button("Toggle outline");
  expect(outlineBtn).toBeDefined();
  expect(host.querySelector(".acpmux-artifact-outline")).toBeNull();
  act(() => outlineBtn!.click());
  const outlineLinks = [...host.querySelectorAll(".acpmux-artifact-outline__link")].map((n) => n.textContent);
  expect(outlineLinks).toEqual(["Release Plan", "Milestones", "Phase 1"]);

  // Open ⋮ Artifact actions menu
  const moreBtn = button("Artifact actions");
  expect(moreBtn).toBeDefined();
  await act(async () => moreBtn!.click());

  const menuItem = (value: string) => window.document.querySelector<HTMLElement>(`[data-value="${value}"]`);
  expect(menuItem("copy")).toBeTruthy();
  expect(menuItem("copy-path")).toBeTruthy();
  expect(menuItem("export")).toBeTruthy();
  expect(menuItem("export-pdf")).toBeTruthy();
  expect(menuItem("share")).toBeTruthy();

  await act(async () => menuItem("copy-path")!.click());
  expect(copied).toEqual(["/Users/demo/.acpmux/artifacts/items/release/meta.json"]);

  await act(async () => moreBtn!.click());
  await act(async () => menuItem("export-pdf")!.click());
  expect(pdfCalls.length).toBe(1);
  expect(pdfCalls[0]![1]).toBe("Release Plan");
  expect(pdfCalls[0]![0]).toContain("script-src 'none'");

  await act(async () => moreBtn!.click());
  await act(async () => menuItem("share")!.click());
  expect(shareCalls).toEqual(["Release Plan"]);
});

test("SessionArtifactShelf filters by search and kind and opens clicked row directly", async () => {
  const { createRoot } = await import("react-dom/client");
  const { SessionArtifactShelf } = await import("../src/agent-session/acpmux/conversation/SessionArtifactShelf");

  const selected: string[] = [];
  const items = [
    {
      key: "a1",
      title: "Latency Deep Dive",
      artifact: { kind: "markdown" as const, lang: "md", code: "# Latency", path: "/artifacts/latency.md" },
      versionCount: 2,
      pinned: true,
    },
    {
      key: "a2",
      title: "Interactive Dashboard",
      artifact: { kind: "html" as const, lang: "tsx", code: "export default () => <div/>" },
      versionCount: 3,
      fromSubagent: true,
      subagentLabel: "UI Prototype Subagent",
    },
    {
      key: "a3",
      title: "Architecture Diagram",
      artifact: { kind: "svg" as const, lang: "svg", code: "<svg/>" },
      versionCount: 1,
    },
  ];

  act(() => root?.unmount());
  root = createRoot(host);
  act(() =>
    root!.render(
      <SessionArtifactShelf
        items={items}
        activeKey="a1"
        onSelect={(item) => selected.push(item.key)}
        onClose={() => {}}
      />,
    ),
  );

  expect(host.querySelectorAll(".acpmux-artifact-shelf__row").length).toBe(3);

  // Filter by HTML / React chip
  act(() => button("HTML / React")!.click());
  const htmlRows = [...host.querySelectorAll(".acpmux-artifact-shelf__row")];
  expect(htmlRows.length).toBe(1);
  expect(htmlRows[0]!.textContent).toContain("Interactive Dashboard");
  expect(htmlRows[0]!.textContent).toContain("UI Prototype Subagent");
  expect(htmlRows[0]!.textContent).toContain("v3");

  // Click row directly to open
  act(() => (htmlRows[0] as HTMLButtonElement).click());
  expect(selected).toEqual(["a2"]);
});
