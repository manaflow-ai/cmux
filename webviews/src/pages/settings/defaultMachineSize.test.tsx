// Settings > Cloud > Default Machine Size (`cloud.defaultMachineSize`): plan-aware menu of Cloud
// machine sizes. Sizes above the account's plan (Plus / Pro / Max) are disabled and labelled with
// the required plan. Picking a size writes it; Automatic resets the key.
import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { installDom } from "./testDom";
import type { SchemaRow } from "./schema";

const restore = installDom();
afterAll(() => restore());
const { renderCard, changeValue, ops, settle } = await import("./testing");
const { SettingsContext } = await import("./context");
const { DefaultMachineSizeEditor, DEFAULT_MACHINE_SIZE_KEY } = await import("./editors/DefaultMachineSizeEditor");
const { defaultMachineSizeOptions } = await import("./editors/defaultMachineSize");

const row = { key: DEFAULT_MACHINE_SIZE_KEY, kind: "choice", default: "auto" } as unknown as SchemaRow;

test("Plus locks Large, XL, and 2XL; Pro unlocks Large and locks XL/2XL; Max unlocks all", () => {
  const plus = defaultMachineSizeOptions("auto", {
    plan_id: "next_plus",
    max_cpu: 4,
    memory_options_mb: [4096, 8192, 16384],
  });
  expect(plus.options.filter((o) => !o.locked).map((o) => o.value)).toEqual(["auto", "sm", "md"]);
  expect(plus.options.filter((o) => o.locked).map((o) => [o.value, o.requiresPlan])).toEqual([
    ["lg", "Pro"],
    ["xl", "Max"],
    ["2xl", "Max"],
  ]);

  const pro = defaultMachineSizeOptions("lg", {
    plan_id: "next_pro",
    max_cpu: 8,
    memory_options_mb: [4096, 8192, 16384, 32768],
  });
  expect(pro.options.filter((o) => !o.locked).map((o) => o.value)).toEqual(["auto", "sm", "md", "lg"]);
  expect(pro.selectedLockedPlan).toBeUndefined();

  const max = defaultMachineSizeOptions("2xl", {
    plan_id: "next_max",
    max_cpu: 32,
    memory_options_mb: [4096, 8192, 16384, 32768, 65536],
  });
  expect(max.options.every((o) => !o.locked)).toBe(true);
  expect(max.selectedLockedPlan).toBeUndefined();
  expect(defaultMachineSizeOptions("auto", { plan_id: "next_max" }).options.every((o) => !o.locked)).toBe(true);
  expect(defaultMachineSizeOptions("auto", { plan_id: "max", max_cpu: 32 }).options.every((o) => !o.locked)).toBe(true);

  const downgraded = defaultMachineSizeOptions("xl", { plan_id: "next_pro", max_cpu: 8 });
  expect(downgraded.selected).toBe("xl");
  expect(downgraded.selectedLockedPlan).toBe("Max");
});

test("classic plans size by the server's classic limits: Plus (`go`), Pro, Founders and Team unlock Large, Max all", () => {
  const unlocked = (plan_id: string) =>
    defaultMachineSizeOptions("auto", { plan_id })
      .options.filter((o) => !o.locked)
      .map((o) => o.value);
  for (const plan of ["go", "pro", "founders", "team"]) expect(unlocked(plan)).toEqual(["auto", "sm", "md", "lg"]);
  expect(unlocked("max")).toEqual(["auto", "sm", "md", "lg", "xl", "2xl"]);
  expect(defaultMachineSizeOptions("auto", { plan_id: "go" }).cloudLocked).toBe(false);
});

test("no Cloud plan locks Cloud: every size but Automatic needs a plan, and the editor says Plus with a lock", async () => {
  const none = defaultMachineSizeOptions("auto", { plan_id: "none" });
  expect(none.cloudLocked).toBe(true);
  expect(none.options.filter((o) => !o.locked).map((o) => o.value)).toEqual(["auto"]);
  expect(defaultMachineSizeOptions("auto", { plan_id: "next_plus", max_cpu: 4 }).cloudLocked).toBe(false);
  expect(defaultMachineSizeOptions("auto", null).cloudLocked).toBe(false);

  const stubStore = {
    cloudPlan: async () => ({ plan_id: "none" }),
    set: async () => undefined,
    reset: async () => undefined,
  };
  const page = await renderCard(
    <SettingsContext.Provider value={{ store: stubStore as never, router: null as never }}>
      <DefaultMachineSizeEditor row={row} value="auto" disabled={false} labelId="size" />
    </SettingsContext.Provider>,
  );
  await act(async () => {
    await settle();
  });
  const badge = page.container.querySelector<HTMLElement>('[data-default-machine-size-locked="Plus"]');
  expect(badge).not.toBeNull();
  expect(badge?.querySelector("svg")).not.toBeNull();
  expect(badge?.textContent).toContain("Cloud needs cmux NEXT Plus");
  const options = [...page.container.querySelectorAll<HTMLOptionElement>("option")];
  expect(options.filter((o) => !o.disabled).map((o) => o.value)).toEqual(["auto"]);
  page.unmount();
});

test("picking a concrete size writes the key and picking Automatic resets it", async () => {
  const page = await renderCard(<DefaultMachineSizeEditor row={row} value="auto" disabled={false} labelId="size" />);
  const select = page.container.querySelector<HTMLSelectElement>("select")!;
  expect(select.value).toBe("auto");
  await changeValue(select, "md");
  expect(ops(page.provider, "cmux.settings.set")).toContainEqual({ key: DEFAULT_MACHINE_SIZE_KEY, value: "md" });
  await changeValue(select, "auto");
  expect(ops(page.provider, "cmux.settings.reset")).toContainEqual({ key: DEFAULT_MACHINE_SIZE_KEY });
  page.unmount();
});
