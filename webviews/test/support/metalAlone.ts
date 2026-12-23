// The app's transcript where the page's own does not show ("Metal only"): what a press opens is laid over the app's rows
// (metalRows/AppBox.tsx), in a pane with measures a test can count on.
import { act } from "react";
import type { SimScenario } from "../../src/agent-session/acpmux/sim/script";
import type { MetalRowsHarness } from "./metalRowsHarness";

/** The pane at 20, 10 in the window, its transcript from 100 to 600. */
const PANE = { left: 20, top: 10, width: 800, height: 700 };
const SCROLLER = { left: 20, top: 100, width: 800, height: 500 };
export const boxed = <Node extends HTMLElement>(node: Node, box: () => Partial<typeof PANE>): Node => {
  node.getBoundingClientRect = () => {
    const { left = 0, top = 0, width = 0, height = 0 } = box();
    return { left, top, width, height, x: left, y: top, right: left + width, bottom: top + height, toJSON: () => ({}) };
  };
  return node;
};

/** Brings `pane` to the end of `scenario`, the app's rows alone in it. What it returns says that an element grew. */
export async function appAlone(pane: MetalRowsHarness, scenario: SimScenario): Promise<() => Promise<void>> {
  document.documentElement.dataset.metalTranscript = "solo";
  const shell = boxed(document.createElement("section"), () => PANE);
  shell.className = "acpmux-shell";
  const scroller = boxed(document.createElement("div"), () => SCROLLER);
  scroller.className = "acpmux-scroll";
  scroller.style.overflowY = "auto";
  shell.append(scroller);
  document.body.append(shell);

  const sizes = new Set<() => void>();
  // An editor is 40 for its buttons and 20 for each of its lines, anything else 90.
  const tall = () => (field() ? 40 + 20 * field()!.value.split("\n").length : 90);
  globalThis.ResizeObserver = class {
    constructor(private readonly heard: () => void) {}
    observe(node: HTMLElement) {
      if (node.closest(".metal-edit")) boxed(node, () => ({ height: tall() }));
      sizes.add(this.heard);
    }
    unobserve() {}
    disconnect() {
      sizes.delete(this.heard);
    }
  } as unknown as typeof ResizeObserver;
  await pane.at(scenario.steps.length - 1);
  // The page knows which prompts it can fork before once it has their rows.
  await pane.at(scenario.steps.length - 1);
  return async () => {
    await act(async () => {
      for (const heard of sizes) heard();
    });
    await pane.settle();
  };
}

export const editor = () => document.querySelector<HTMLElement>(".metal-edit");
export const field = () => editor()?.querySelector("textarea");
export const place = () => {
  const { left, top, width, height } = editor()!.style;
  const { marginTop } = (editor()!.firstElementChild as HTMLElement).style;
  return editor()!.hasAttribute("data-shown") ? { left, top, width, height, marginTop } : undefined;
};
export async function type(text: string) {
  const { set } = Object.getOwnPropertyDescriptor(window.HTMLTextAreaElement.prototype, "value")!;
  await act(async () => {
    set!.call(field(), text);
    field()!.dispatchEvent(new window.Event("input", { bubbles: true }));
  });
}
export const keyed = async (pane: MetalRowsHarness, key: string) => {
  await act(async () => void field()!.dispatchEvent(new window.KeyboardEvent("keydown", { key, bubbles: true })));
  await pane.settle();
};
