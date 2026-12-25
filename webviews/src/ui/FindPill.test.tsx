import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import fs from "node:fs";
import path from "node:path";
import { installDom } from "../pages/settings/testDom";

const restore = installDom();
afterAll(() => restore());
const { createRoot } = await import("react-dom/client");
const { FindPill } = await import("./FindPill");

const none = () => undefined;
const baseLabels = {
  placeholder: "Find",
  previous: "Previous",
  next: "Next",
  close: "Close",
};

async function renderPill(node: React.ReactNode) {
  const host = document.createElement("div");
  document.body.append(host);
  const root = createRoot(host);
  await act(async () => root.render(node));
  return {
    host,
    cleanup: async () => {
      await act(async () => root.unmount());
      host.remove();
    },
  };
}

test("applies width modifier classes matching control density", async () => {
  const plain = await renderPill(
    <FindPill
      query="retry"
      onQueryChange={none}
      status="1 of 18"
      noMatches={false}
      canStep
      onNext={none}
      onPrevious={none}
      onClose={none}
      labels={baseLabels}
      icon={() => null}
    />,
  );
  const plainRoot = plain.host.querySelector(".find-pill")!;
  expect(plainRoot.classList.contains("find-pill--toggles")).toBe(false);
  expect(plainRoot.classList.contains("find-pill--terminal")).toBe(false);
  await plain.cleanup();

  const withCase = await renderPill(
    <FindPill
      query="retry"
      onQueryChange={none}
      status="1 of 18"
      noMatches={false}
      canStep
      onNext={none}
      onPrevious={none}
      onClose={none}
      matchCase={false}
      onMatchCaseChange={none}
      labels={{ ...baseLabels, matchCase: "Match Case" }}
      icon={() => null}
    />,
  );
  const caseRoot = withCase.host.querySelector(".find-pill")!;
  expect(caseRoot.classList.contains("find-pill--toggles")).toBe(true);
  expect(caseRoot.classList.contains("find-pill--terminal")).toBe(false);
  await withCase.cleanup();

  const terminal = await renderPill(
    <FindPill
      query="retry"
      onQueryChange={none}
      status="3 of 1,204+"
      noMatches={false}
      canStep
      onNext={none}
      onPrevious={none}
      onClose={none}
      matchCase={false}
      onMatchCaseChange={none}
      wholeWord={false}
      onWholeWordChange={none}
      regex={false}
      onRegexChange={none}
      labels={{ ...baseLabels, matchCase: "Match Case", wholeWord: "Whole Word", regex: "Regex" }}
      icon={() => null}
    />,
  );
  const terminalRoot = terminal.host.querySelector(".find-pill")!;
  expect(terminalRoot.classList.contains("find-pill--terminal")).toBe(true);
  expect(terminalRoot.classList.contains("find-pill--toggles")).toBe(false);
  await terminal.cleanup();
});

test("findPill.css pins pill width, flexes the field, and locks count formatting", () => {
  const css = fs.readFileSync(path.resolve(import.meta.dir, "./findPill.css"), "utf8");
  const rule = (selector: string) => {
    const escaped = selector.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const match = new RegExp(`(?:^|\\n)${escaped}\\s*\\{([^}]*)\\}`).exec(css);
    return match?.[1] ?? "";
  };

  expect(rule(".find-pill")).toMatch(/width:\s*min\(var\(--find-pill-width\),\s*100%\)/);
  const fieldRule = rule(".find-pill__field");
  expect(fieldRule).toMatch(/flex:\s*1 1 auto/);
  expect(fieldRule).toMatch(/min-width:\s*0/);
  const countRule = rule(".find-pill__count");
  expect(countRule).toMatch(/flex:\s*none/);
  expect(countRule).toMatch(/font-variant-numeric:\s*tabular-nums/);
  expect(countRule).toMatch(/white-space:\s*nowrap/);
});

test("Escape closes FindPill from focused buttons without double-closing from the search input", async () => {
  let closes = 0;
  const rendered = await renderPill(
    <FindPill
      query="foo"
      onQueryChange={none}
      status="1 of 2"
      noMatches={false}
      canStep
      onNext={none}
      onPrevious={none}
      onClose={() => {
        closes += 1;
      }}
      matchCase={false}
      onMatchCaseChange={none}
      labels={{ ...baseLabels, matchCase: "Match Case" }}
      icon={() => null}
    />,
  );
  const caseBtn = rendered.host.querySelector<HTMLButtonElement>("button[aria-label='Match Case']")!;
  const input = rendered.host.querySelector<HTMLInputElement>("input.find-pill__field")!;
  await act(async () => {
    caseBtn.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
  });
  expect(closes).toBe(1);
  await act(async () => {
    input.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
  });
  expect(closes).toBe(2);
  await rendered.cleanup();
});
