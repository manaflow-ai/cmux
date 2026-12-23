// l10n-allow-file: test fixtures.
import { act, type ReactNode } from "react";
import { afterEach, expect, test } from "bun:test";
import { metalRowsHarness, type MetalRowsHarness } from "../../../../test/support/metalRowsHarness";
import { editableTurns } from "../conversation/editPrompt";
import { TurnActionsContext, type TurnActions } from "../conversation/turnActions";
import { SimBuilder } from "../sim/script";

let open: MetalRowsHarness | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});

/** The pane at 20, 10 in the window, its transcript from 100 to 600. */
const PANE = { left: 20, top: 10, width: 800, height: 700 };
const SCROLLER = { left: 20, top: 100, width: 800, height: 500 };
const boxed = <Node extends HTMLElement>(node: Node, box: () => Partial<typeof PANE>): Node => {
  node.getBoundingClientRect = () => {
    const { left = 0, top = 0, width = 0, height = 0 } = box();
    return { left, top, width, height, x: left, y: top, right: left + width, bottom: top + height, toJSON: () => ({}) };
  };
  return node;
};

/** A chat of three turns in the app alone, where an edited prompt is sent as `sent` says; `resized`: an element grew. */
async function chat() {
  const sent: unknown[][] = [];
  const actions = (): TurnActions => ({
    edit: {
      seqs: editableTurns(open?.rows() ?? [], true),
      send: async (...what) => sent.push(what) > 0,
    },
  });
  const around = (transcript: ReactNode) => (
    <TurnActionsContext.Provider value={actions()}>{transcript}</TurnActionsContext.Provider>
  );
  const b = new SimBuilder("edit", "a chat of three turns");
  for (const plant of ["ferns", "beans", "moss"])
    b.prompt(`Water the ${plant}.`).say(`The ${plant} are wet.`).turnEnd();
  const scenario = b.build();
  open = await metalRowsHarness(scenario, { markdown: true, around });
  document.documentElement.dataset.metalTranscript = "solo";
  const shell = boxed(document.createElement("section"), () => PANE);
  shell.className = "acpmux-shell";
  const scroller = boxed(document.createElement("div"), () => SCROLLER);
  scroller.className = "acpmux-scroll";
  scroller.style.overflowY = "auto";
  shell.append(scroller);
  document.body.append(shell);

  const sizes = new Set<() => void>();
  // 40 for its buttons and 20 for each of its lines.
  const tall = () => 40 + 20 * (field()?.value.split("\n").length ?? 0);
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
  const resized = async () => {
    await act(async () => {
      for (const heard of sizes) heard();
    });
    await open!.settle();
  };
  await open.at(scenario.steps.length - 1);
  // The page knows which prompts it can fork before once it has their rows.
  await open.at(scenario.steps.length - 1);
  const prompts = open.app.rows.filter(({ k }) => k === "prompt").map(({ id }) => id);
  return { sent, resized, prompts };
}

const editor = () => document.querySelector<HTMLElement>(".metal-edit");
const field = () => editor()?.querySelector("textarea");
const row = (id: string) => open!.app.rows.find((one) => one.id === id)!;
const place = () => {
  const { left, top, width, height } = editor()!.style;
  const { marginTop } = (editor()!.firstElementChild as HTMLElement).style;
  return editor()!.hasAttribute("data-shown") ? { left, top, width, height, marginTop } : undefined;
};
async function type(text: string) {
  const { set } = Object.getOwnPropertyDescriptor(window.HTMLTextAreaElement.prototype, "value")!;
  await act(async () => {
    set!.call(field(), text);
    field()!.dispatchEvent(new window.Event("input", { bubbles: true }));
  });
}
const press = async (key: string) => {
  await act(async () => void field()!.dispatchEvent(new window.KeyboardEvent("keydown", { key, bubbles: true })));
  await open!.settle();
};

test("a prompt opened for typing in the app leaves a box that the page's editor stands over, and is sent from there", async () => {
  const { sent, resized, prompts } = await chat();
  const id = prompts.at(-1)!;
  const was = row(id);
  await open!.press(id, "edit");
  await resized();
  expect(row(id)).toMatchObject({ k: "prompt", text: "", editing: { h: 60 } });
  expect(row(id).buttons ?? row(id).md ?? row(id).at).toBeUndefined();
  expect(row(id).above).toBe(was.above);
  // It has the keyboard before the app says where it is, and shows after.
  expect(field()!.value).toBe("Water the moss.");
  expect(document.activeElement).toBe(field()!);
  expect(place()).toBeUndefined();
  await open!.say({ editing: { id, x: 300, y: 400, w: 420 } });
  expect(place()).toEqual({ left: "280px", top: "390px", width: "420px", height: "60px", marginTop: "0px" });
  // The app is told where it stands, to leave it that place.
  boxed(editor()!, () => ({ left: 300, top: 400, width: 420, height: 60 }));
  expect(await open!.over(1)).toMatchObject([{ left: 300, top: 400, right: 720, bottom: 460 }]);

  // The box follows its height, and what is over or under the transcript is cut off.
  await type("Water the moss.\nAnd the stones.\nTwice.");
  await resized();
  expect(row(id).editing).toEqual({ h: 100 });
  await open!.say({ editing: { id, x: 300, y: 550, w: 420 } });
  expect(place()).toMatchObject({ top: "540px", height: "50px", marginTop: "0px" });
  await open!.say({ editing: { id, x: 300, y: 70, w: 420 } });
  expect(place()).toMatchObject({ top: "90px", height: "70px", marginTop: "-30px" });
  // Scrolled far away: out of sight, its words and the keyboard kept.
  await open!.say({ editing: null });
  expect(place()).toBeUndefined();
  expect(await open!.over(0)).toEqual([]);
  expect(document.activeElement).toBe(field()!);

  await press("Enter");
  expect(sent).toEqual([[id, expect.any(Number), "Water the moss.\nAnd the stones.\nTwice."]]);
  expect(editor()).toBeNull();
  expect(row(id)).toEqual({ ...was, v: row(id).v });
});

test("what was typed in a prompt is there again after another was opened, and Escape leaves it as it was", async () => {
  const { sent, resized, prompts } = await chat();
  const [one, other] = prompts.slice(-2) as [string, string];
  await open!.press(one, "edit");
  await resized();
  await type("Water nothing.");
  await open!.press(other, "edit");
  await resized();
  expect([row(one).editing, row(other).editing]).toEqual([undefined, { h: 60 }]);
  expect(field()!.value).toBe("Water the moss.");
  // A place said late of the one that was open before.
  await open!.say({ editing: { id: one, x: 300, y: 400, w: 420 } });
  expect(place()).toBeUndefined();

  await open!.press(one, "edit");
  await resized();
  expect(field()!.value).toBe("Water nothing.");
  await press("Escape");
  expect(editor()).toBeNull();
  expect(row(one)).toMatchObject({ k: "prompt", text: "Water the beans.", buttons: expect.any(Array) });
  await open!.press(one, "edit");
  expect(field()!.value).toBe("Water the beans.");
  expect(sent).toEqual([]);
});
