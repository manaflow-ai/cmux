// Settings > Chief: the single Chief's editor opens directly inline on the page (no Chiefs list,
// no Edit Chief header, no Engine row, no Agent harnesses), uses real catalog-enriched backends
// with per-model efforts, and ends Backend with "Connect other models…" to open Settings > Models.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, changeValue, ops } = await import("./testing");
const { parseLocation } = await import("./router");

const card = (container: ParentNode) => container.querySelector<HTMLElement>('[data-card="chiefs"]')!;

test("Settings > Chief opens the Chief editor directly inline with no Chiefs list or Edit Chief header", async () => {
  const page = await renderPage({ path: "/settings/chief" });
  await settle();
  const root = card(page.container);
  expect(root.querySelector(".group-title")?.textContent).toBe("Profile");
  expect(root.querySelector(".ce-head")).toBeNull();
  expect(root.querySelector("[data-chief]")).toBeNull();
  expect(root.querySelector("[data-chief-add]")).toBeNull();
  expect(page.container.querySelector('[data-row-key="home.chiefEngine"]')).toBeNull();
  const editor = root.querySelector<HTMLElement>("section.chief-editor")!;
  expect(editor).not.toBeNull();
  expect(editor.querySelector<HTMLInputElement>('[aria-label="Name"]')!.value).toBe("Chief");
  expect(editor.querySelector(".ce-picture .hc-avatar")?.textContent).toBe("CH");
  expect(editor.querySelector('[role="switch"][data-chief-lock]')).toBeNull();
  expect(editor.querySelector("[data-chief-history]")).toBeNull();
  expect(editor.querySelector('[aria-label="claude"]')).toBeNull();
  expect(editor.querySelectorAll(".ce-textarea-resizer")).toHaveLength(2);
  expect(editor.querySelector(".ce-grant-note")?.textContent).toBeTruthy();
  expect(editor.querySelectorAll("[data-chief-backend] .ce-setting-row .ce-note").length).toBeGreaterThanOrEqual(3);
  expect(page.container.querySelector('[data-row-key="home.chiefBubbleStyle"] .row-help')?.textContent).toBeTruthy();
  expect(page.container.querySelector('[data-row-key="chief.permissionMode"] .row-help')?.textContent).toBeTruthy();
  page.unmount();
});

test("Backend omits Default (Chief's usual), populates real catalog models and efforts, and links to Models", async () => {
  const page = await renderPage({ path: "/settings/chief" });
  await settle();
  const editor = card(page.container).querySelector<HTMLElement>("section.chief-editor")!;
  const backend = editor.querySelector<HTMLSelectElement>('select[aria-label="Backend"]')!;
  expect(backend.value).toBe("claude");
  const labels = [...backend.options].map((option) => option.textContent);
  expect(labels).not.toContain("Default (Chief's usual)");
  expect(labels).toContain("Claude Code");
  expect(labels.at(-1)).toBe("Connect other models…");

  const model = editor.querySelector<HTMLSelectElement>('select[aria-label="Model"]')!;
  expect(model.value).toBe("claude-opus-5-5");
  expect(model.selectedOptions[0]!.textContent).toBe("Opus 5.5");

  const effort = editor.querySelector<HTMLSelectElement>('select[aria-label="Effort"]')!;
  expect(effort.value).toBe("medium");
  expect([...effort.options].map((option) => option.value)).toEqual(["low", "medium", "high", "xhigh", "max"]);

  // Picking a model applies immediately (no Save button) and hides Effort when the model has none.
  await changeValue(model, "claude-haiku-4-5");
  await settle();
  expect(editor.querySelector('select[aria-label="Effort"]')).toBeNull();
  expect(editor.querySelector("[data-chief-profile-actions]")).toBeNull();
  expect(ops(page.provider, "cmux.chief.profile.update").at(-1)).toMatchObject({
    chief: "agent_chief",
    harness: "claude",
    model: "claude-haiku-4-5",
  });

  // Toggling a Tool applies immediately with no Save button.
  await act(async () => editor.querySelector<HTMLInputElement>('[aria-label="Use the browser"]')!.click());
  await settle();
  expect(editor.querySelector("[data-chief-profile-actions]")).toBeNull();
  expect((ops(page.provider, "cmux.chief.profile.update").at(-1) as { tools?: string[] } | undefined)?.tools).toContain(
    "browser",
  );

  // Picking the trailing option opens Settings > Models.
  await changeValue(backend, "__connect-models__");
  await settle();
  expect(parseLocation(page.history.location.href).section).toBe("models");
  page.unmount();
});

test("editing profile fields reveals Save and Cancel above Backend; Save writes through the host relay", async () => {
  const page = await renderPage({ path: "/settings/chief" });
  await settle();
  const editor = card(page.container).querySelector<HTMLElement>("section.chief-editor")!;
  expect(editor.querySelector("[data-chief-profile-actions]")).toBeNull();
  expect(editor.querySelector("footer.ce-actions")).toBeNull();
  const name = editor.querySelector<HTMLInputElement>('[aria-label="Name"]')!;
  await changeValue(name, "Ship Chief");
  await settle();
  const actions = editor.querySelector<HTMLElement>("[data-chief-profile-actions]")!;
  const backendCard = editor.querySelector<HTMLElement>("[data-chief-backend]")!;
  expect(actions).not.toBeNull();
  expect(Boolean(actions.compareDocumentPosition(backendCard) & Node.DOCUMENT_POSITION_FOLLOWING)).toBe(true);
  await act(async () => {
    editor.querySelector("form")!.dispatchEvent(new window.Event("submit", { bubbles: true, cancelable: true }));
  });
  await settle();
  expect(ops(page.provider, "cmux.chief.profile.update").at(-1)).toMatchObject({
    chief: "agent_chief",
    display_name: "Ship Chief",
  });
  expect(card(page.container).querySelector("section.chief-editor")).not.toBeNull();
  expect(card(page.container).querySelector<HTMLInputElement>('[aria-label="Name"]')!.value).toBe("Ship Chief");
  expect(card(page.container).querySelector("[data-chief-profile-actions]")).toBeNull();
  page.unmount();
});

test("the Chief file picker previews stills under the app's image policy", async () => {
  const page = await renderPage({ path: "/settings/chief" });
  await settle();
  const root = card(page.container);
  const input = root.querySelector<HTMLInputElement>('input[type="file"]')!;
  // jsdom reads real Files but does not decode images. Model the page policy here.
  const original = window.Image;
  window.Image = class {
    naturalWidth = 120;
    naturalHeight = 80;
    onload?: () => void;
    onerror?: () => void;
    set src(url: string) {
      if (url.startsWith("data:image/")) this.onload?.();
      else this.onerror?.();
    }
  } as unknown as typeof window.Image;
  try {
    for (const type of ["image/png", "image/jpeg"]) {
      const file = new window.File(["picture"], "photo", { type });
      Object.defineProperty(input, "files", { configurable: true, value: [file] });
      await act(async () => {
        input.dispatchEvent(new window.Event("change", { bubbles: true }));
      });
      await settle();
      expect(root.querySelector(".ce-error")).toBeNull();
      expect(root.querySelector(".lg-picture-crop img")?.getAttribute("src")).toBe(
        `data:${type};base64,${btoa("picture")}`,
      );
      expect(root.querySelector("[data-chief-profile-actions]")).not.toBeNull();
    }
  } finally {
    window.Image = original;
    page.unmount();
  }
});

test("a Chief with its own picture draws it instead of the CH monogram", async () => {
  const page = await renderPage({
    path: "/settings/chief",
    setup: (provider) => {
      provider.chiefs[0]!.avatar = { sha256: "deadbeef", media_type: "image/png", bytes: 12 };
      provider.chiefAvatars.set("agent_chief", { media_type: "image/png", data: "AAAA" });
    },
  });
  await settle();
  const pictureBtn = card(page.container).querySelector<HTMLButtonElement>(".ce-picture")!;
  expect(pictureBtn.getAttribute("title")).toBeNull();
  expect(pictureBtn.querySelector(".ce-picture-overlay svg")).not.toBeNull();
  expect(card(page.container).querySelector(".ce-picture-actions .ce-picture-btn")).not.toBeNull();
  const picture = pictureBtn.querySelector<HTMLImageElement>("img");
  expect(picture?.getAttribute("src")).toBe("data:image/png;base64,AAAA");
  page.unmount();
});
