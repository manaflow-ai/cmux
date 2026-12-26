// Model Picker Style "menu" (chatDisplay.ts MODEL_PICKER_STYLE_KEY) is the person's or the profile's own pick:
// an app's search layout (`cmux.composer.model.picker/1`, `reasoningMenu`) must not turn a Claude chat's
// compact menu back into the full picker with the harness rail (customize-app-profiles parity r31,
// claude-code-app model_effort_picker). Without "menu", that layout still opens the full picker.
import { afterEach, expect, test } from "bun:test";
import React from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { MODEL_PICKER_STYLE_KEY, setChatDisplay } from "./chatDisplay";
import { ModelPicker } from "./ModelPicker";
import type { ModelPickerProps } from "./modelPickerLayout";

const model = (id: string, name: string) => ({ id, name, efforts: ["low", "medium", "high"] });

const base: ModelPickerProps = {
  catalog: [
    {
      id: "claude",
      name: "Claude Code",
      pickable: true,
      models: [model("claude-opus-5-5", "Opus 5.5"), model("claude-sonnet-5-5", "Sonnet 5.5")],
    },
  ],
  harness: "claude",
  model: "claude-opus-5-5",
  label: "Opus 5.5",
  efforts: [],
  recents: [],
  quick: {},
  reasoningMenu: "separate",
  onLand: () => undefined,
  onEffort: () => undefined,
  onHarness: () => undefined,
  onCombo: () => undefined,
  onSetUpPick: () => undefined,
};

const html = () => renderToStaticMarkup(<ModelPicker {...base} />);

afterEach(() => setChatDisplay({}));

test("menu style opens the compact menu even when an app asks for the search layout", () => {
  setChatDisplay({ [MODEL_PICKER_STYLE_KEY]: "menu" });
  expect(html()).toContain('aria-haspopup="menu"');
});

test("without menu style, the app's search layout keeps the full picker", () => {
  setChatDisplay({});
  expect(html()).not.toContain('aria-haspopup="menu"');
});
