import { describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import {
  MODEL_CATALOG,
  PERMISSION_MODES,
  REASONING_LEVELS,
} from "../app/[locale]/(landing)/next/live-demo/interactive-data";
import { ModelPickerPopover } from "../app/[locale]/(landing)/next/live-demo/model-picker-popover";
import { NewTabPane } from "../app/[locale]/(landing)/next/live-demo/new-tab-pane";
import { mayTakeTypingFocus } from "../app/[locale]/(landing)/next/live-demo/typing-focus";

// Issue 79080: the /next demo's New Tab composer drew a blinking caret while focus stayed on
// the page body, so a visitor typed into the page itself and the cmux browser's link hints
// (`f`) labelled every link. A demo composer draws its caret only where keys actually go.

const noop = () => {};
const model = MODEL_CATALOG[0];

function newTab(tourInput: string | null = null, tourPlaying = false) {
  return renderToStaticMarkup(
    <NewTabPane
      embedded
      project="cmux"
      machine="This Mac"
      selectedModel={model}
      reasoning={REASONING_LEVELS[0]}
      fastMode={false}
      permissionMode={PERMISSION_MODES[0]}
      modelPickerOpen={false}
      tourPlaying={tourPlaying}
      tourInput={tourInput}
      projectIndex={0}
      machineIndex={0}
      onSelectProject={noop}
      onSelectMachine={noop}
      onNeedsApp={noop}
      onSelectPermission={noop}
      onToggleModelPicker={noop}
      onCloseModelPicker={noop}
      onSelectModel={noop}
      onSelectReasoning={noop}
      onToggleFast={noop}
      onSubmitPrompt={noop}
    />,
  );
}

function modelPicker(forcedProvider: "claude" | null = null, tourPlaying = false) {
  return renderToStaticMarkup(
    <ModelPickerPopover
      open
      selectedModel={model}
      reasoning={REASONING_LEVELS[0]}
      fastMode={false}
      forcedProvider={forcedProvider}
      tourPlaying={tourPlaying}
      onSelectModel={noop}
      onSelectReasoning={noop}
      onToggleFast={noop}
      onClose={noop}
    />,
  );
}

const element = (tagName: string, extra: Record<string, unknown> = {}) =>
  ({ tagName, isContentEditable: false, ...extra }) as unknown as Element;

describe("/next live demo composers draw a caret only where typed keys go", () => {
  test("a New Tab composer without focus draws no caret", () => {
    expect(newTab()).not.toContain("nt-amber-caret");
  });

  test("the tour's scripted composer keeps its caret", () => {
    expect(newTab("")).toContain("nt-amber-caret");
  });

  test("the model picker's search draws no caret before it has focus, and takes focus", () => {
    const html = modelPicker();
    expect(html).not.toContain("nt-amber-caret");
    expect(html).toMatch(/<input[^>]*class="mp-search-input"[^>]*autofocus|<input[^>]*autofocus[^>]*class="mp-search-input"/i);
  });

  test("the tour's model picker keeps its caret and leaves focus alone", () => {
    const html = modelPicker("claude");
    expect(html).toContain("nt-amber-caret");
    expect(html).not.toMatch(/autofocus/i);
  });

  // The tour opens a New Tab and the model picker before it types or picks a provider.
  test("a New Tab the tour opens, before it types, is the tour's: it keeps its caret", () => {
    expect(newTab(null, true)).toContain("nt-amber-caret");
  });

  test("a model picker the tour opens, before it picks a provider, leaves focus alone", () => {
    const html = modelPicker(null, true);
    expect(html).toContain("nt-amber-caret");
    expect(html).not.toMatch(/autofocus/i);
  });

  test("an opening composer never takes focus from a text field", () => {
    expect(mayTakeTypingFocus(null)).toBe(true);
    expect(mayTakeTypingFocus(element("BODY"))).toBe(true);
    expect(mayTakeTypingFocus(element("BUTTON"))).toBe(true);
    expect(mayTakeTypingFocus(element("INPUT", { type: "checkbox" }))).toBe(true);
    expect(mayTakeTypingFocus(element("INPUT", { type: "text" }))).toBe(false);
    expect(mayTakeTypingFocus(element("INPUT", { type: "" }))).toBe(false);
    expect(mayTakeTypingFocus(element("TEXTAREA"))).toBe(false);
    expect(mayTakeTypingFocus(element("DIV", { isContentEditable: true }))).toBe(false);
  });
});
