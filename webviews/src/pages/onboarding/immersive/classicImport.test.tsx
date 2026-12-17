import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import { createStrings } from "../../shared/i18n";
import table from "../generated/strings.json";
import { ImmersiveOnboardingRoot, type ImmersivePayload } from "./ImmersiveOnboarding";
import { basePayload } from "./testPayload";

const restore = installDom();
const mounted: Array<{ root: Root; el: HTMLElement }> = [];
afterEach(async () => {
  while (mounted.length > 0) {
    const item = mounted.pop()!;
    await act(async () => item.root.unmount());
    item.el.remove();
  }
  document.documentElement.classList.remove("cmux-immersive");
});
afterAll(restore);

test("Import stage shows only browser data when cmux Classic left nothing to import", async () => {
  const client = {
    call: async () => ({}) as never,
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const el = document.createElement("div");
  document.body.append(el);
  const reactRoot = createRoot(el);
  mounted.push({ root: reactRoot, el });
  await act(async () =>
    reactRoot.render(
      <ImmersiveOnboardingRoot client={client} initial={basePayload()} strings={createStrings(table, ["en"])} />,
    ),
  );

  expect(el.querySelector(".imm-classic-card")).toBeNull();
  expect(el.querySelector(".imm-card-title")?.textContent).toBe("Import Browser Data");
  expect(el.textContent).not.toContain("cmux Classic");
});

async function renderImport(classicImport: ImmersivePayload["classicImport"]) {
  const sent: Array<Record<string, unknown>> = [];
  const client = {
    call: async (_op: string, params: unknown) => {
      sent.push(params as Record<string, unknown>);
      return {} as never;
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  const el = document.createElement("div");
  document.body.append(el);
  const reactRoot = createRoot(el);
  mounted.push({ root: reactRoot, el });
  await act(async () =>
    reactRoot.render(
      <ImmersiveOnboardingRoot
        client={client}
        initial={{ ...basePayload(), classicImport }}
        strings={createStrings(table, ["en"])}
      />,
    ),
  );
  return { el, sent };
}

const classic = (phase: string, wanted?: boolean) => ({ phase, progress: 0, workspaces: 0, settingsOnly: false, wanted });

test("Import step offers cmux Classic's workspaces checked by default and reports that answer once drawn", async () => {
  const { el, sent } = await renderImport(classic("available"));
  const row = el.querySelector('[data-testid="imm-import-classic-option"]');
  expect(row?.textContent).toContain("Import my cmux Classic workspaces");
  expect(row?.textContent).toContain("They open here when setup ends.");
  const box = row?.querySelector<HTMLInputElement>('input[type="checkbox"]');
  expect(box?.checked).toBe(true);
  expect(sent.filter((params) => params.action === "classicImportWanted")).toEqual([
    { action: "classicImportWanted", on: true },
  ]);
  sent.length = 0;
  await act(async () => box?.click());
  expect(sent.filter((params) => params.action === "classicImportWanted")).toEqual([
    { action: "classicImportWanted", on: false },
  ]);
});

test("Import step's cmux Classic row keeps the person's unchecked answer and hides when nothing is left to import", async () => {
  const unchecked = await renderImport(classic("available", false));
  const box = unchecked.el.querySelector<HTMLInputElement>('[data-testid="imm-import-classic-option"] input');
  expect(box?.checked).toBe(false);
  expect(unchecked.sent.filter((params) => params.action === "classicImportWanted")).toEqual([
    { action: "classicImportWanted", on: false },
  ]);
  for (const phase of ["checking", "unavailable", "alreadyImported"]) {
    const { el, sent } = await renderImport(classic(phase));
    expect(el.querySelector('[data-testid="imm-import-classic-option"]')).toBeNull();
    expect(sent.filter((params) => params.action === "classicImportWanted")).toEqual([]);
  }
});
