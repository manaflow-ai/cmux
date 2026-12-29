import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { SettingsContext, type SettingsContextValue } from "./context";
import { ChoiceSetEditor } from "./editors/ChoiceSetEditor";
import { rowsByKey, type SchemaRow } from "./schema";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(restore);

function mountEditor(row: SchemaRow, value: unknown, writes: unknown[]) {
  const host = document.createElement("div");
  document.body.append(host);
  const root = createRoot(host);
  const ctx = {
    store: { set: async (_key: string, next: unknown) => writes.push(next) },
    router: null,
  } as unknown as SettingsContextValue;
  act(() => {
    root.render(
      <SettingsContext.Provider value={ctx}>
        <ChoiceSetEditor row={row} value={value} disabled={false} labelId="toolbar-buttons" />
      </SettingsContext.Provider>,
    );
  });
  return {
    host,
    unmount() {
      act(() => root.unmount());
      host.remove();
    },
  };
}

test("browser.toolbarButtons renders every schema choice with real icons, native switches, and a live toolbar preview", () => {
  const row = rowsByKey.get("browser.toolbarButtons")!;
  const choices = row.choices ?? [];
  expect(choices.length).toBeGreaterThanOrEqual(5);

  const writes: unknown[] = [];
  const { host, unmount } = mountEditor(row, ["media", "profile"], writes);
  try {
    const items = [...host.querySelectorAll<HTMLElement>("[data-choice]")];
    expect(items.map((el) => el.dataset.choice)).toEqual(choices.map((c) => c.value));

    for (const item of items) {
      expect(item.querySelector("svg")).not.toBeNull();
      expect(item.querySelector('[role="switch"]')).not.toBeNull();
    }

    const previewButtons = [...host.querySelectorAll<HTMLElement>("[data-toolbar-preview-btn]")].map(
      (el) => el.dataset.toolbarPreviewBtn,
    );
    expect(previewButtons).toEqual(["media", "profile"]);

    const downloadsSwitch = host.querySelector<HTMLButtonElement>('[data-choice="downloads"] [role="switch"]');
    expect(downloadsSwitch).not.toBeNull();
    act(() => downloadsSwitch!.click());
    expect(writes).toEqual([["media", "downloads", "profile"]]);

    const mediaSwitch = host.querySelector<HTMLButtonElement>('[data-choice="media"] [role="switch"]');
    act(() => mediaSwitch!.click());
    expect(writes[1]).toEqual(["profile"]);
  } finally {
    unmount();
  }
});

test("ChoiceSetEditor dynamically renders arbitrary toolbar choice lists including all eight icon variants", () => {
  const base = rowsByKey.get("browser.toolbarButtons")!;
  const eightChoices = ["media", "zoom", "favorites", "downloads", "designMode", "theme", "devTools", "profile"].map(
    (value) => ({ value, title: { text: value, key: null } }),
  );
  const row: SchemaRow = { ...base, choices: eightChoices };

  const writes: unknown[] = [];
  const { host, unmount } = mountEditor(row, ["zoom", "designMode", "theme"], writes);
  try {
    const items = [...host.querySelectorAll<HTMLElement>("[data-choice]")];
    expect(items).toHaveLength(8);
    for (const item of items) {
      expect(item.querySelector("svg")).not.toBeNull();
    }
    const previewButtons = [...host.querySelectorAll<HTMLElement>("[data-toolbar-preview-btn]")].map(
      (el) => el.dataset.toolbarPreviewBtn,
    );
    expect(previewButtons).toEqual(["zoom", "designMode", "theme"]);
  } finally {
    unmount();
  }
});
