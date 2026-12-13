import { afterAll, afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import { createStrings } from "../../shared/i18n";
import table from "../generated/strings.json";
import { ImmersiveOnboardingRoot } from "./ImmersiveOnboarding";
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

test("Import stage shows only browser data and never renders an inline cmux Classic card", async () => {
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
