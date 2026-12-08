// Settings > Browser Profiles page tests: lists profiles with avatars and cookie/site summaries,
// rename, avatar & color editing, set-default, delete with confirmation, internal/test profile toggle,
// Add Profile, and deep-link / search routing.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, ops } = await import("./testing");
const { filterPages } = await import("./search");
const { resolveSettingsLink } = await import("./settingsLinks");

function setInputValue(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
  setter?.call(input, value);
  input.dispatchEvent(new Event("input", { bubbles: true }));
}

test("Browser Profiles page lists profiles with avatars, default badge, and cookie/site summaries", async () => {
  const page = await renderPage({ path: "/settings/browserProfiles" });
  expect(page.container.querySelector("[data-section]")?.getAttribute("data-section")).toBe("browserProfiles");
  expect(page.container.querySelector('[data-profile="p-default"] [data-default-badge]')?.textContent).toBe("Default");
  expect(page.container.querySelector('[data-profile="p-work"] [data-default-badge]')).toBeNull();
  const workMeta = page.container.querySelector('[data-profile="p-work"] [data-profile-meta]')?.textContent ?? "";
  expect(workMeta).toContain("42 cookies");
  expect(workMeta).toContain("github.com");
  expect(workMeta).toContain("+2");
  expect(workMeta).toContain("Google Chrome · Work");
  page.unmount();
});

test("renaming a profile updates it via Save button and Enter key", async () => {
  const page = await renderPage({ path: "/settings/browserProfiles" });
  const row = () => page.container.querySelector<HTMLElement>('[data-profile="p-work"]')!;
  await act(async () => row().querySelector<HTMLButtonElement>(".host-toggle")!.click());

  const nameInput = row().querySelector<HTMLInputElement>('input[aria-label="Name"]')!;
  const saveButton = () => row().querySelector<HTMLButtonElement>("[data-rename-save]")!;
  expect(saveButton().disabled).toBe(true);

  await act(async () => setInputValue(nameInput, "  Client Work  "));
  expect(saveButton().disabled).toBe(false);
  await act(async () => saveButton().click());
  await settle();

  const renameCall = page.provider.log.filter((entry) => entry.op === "cmux.app.action.run").at(-1)!;
  expect(renameCall.params).toEqual({
    action: "browserProfile.rename",
    args: { name: "Client Work" },
    target: "browser-profile:p-work",
  });
  expect(row().querySelector(".row-title")?.textContent).toBe("Client Work");
  expect(saveButton().disabled).toBe(true);

  // Escape reverts unsaved edits; Enter submits.
  await act(async () => setInputValue(nameInput, "Temp"));
  await act(async () => {
    nameInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
  });
  expect(nameInput.value).toBe("Client Work");

  await act(async () => setInputValue(nameInput, "Studio"));
  await act(async () => {
    nameInput.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
  });
  await settle();
  expect(row().querySelector(".row-title")?.textContent).toBe("Studio");
  page.unmount();
});

test("changing avatar preset, custom emoji, and color updates the profile", async () => {
  const page = await renderPage({ path: "/settings/browserProfiles" });
  const row = () => page.container.querySelector<HTMLElement>('[data-profile="p-work"]')!;
  await act(async () => row().querySelector<HTMLButtonElement>(".host-toggle")!.click());

  await act(async () => row().querySelector<HTMLButtonElement>('[aria-label="orange"]')!.click());
  await settle();
  expect(page.provider.host.browser_profiles.find((p) => p.id === "p-work")?.color).toBe("orange");

  await act(async () => row().querySelector<HTMLButtonElement>('[data-icon-preset="briefcase.fill"]')!.click());
  await settle();
  expect(page.provider.host.browser_profiles.find((p) => p.id === "p-work")?.icon).toBe("briefcase.fill");
  expect(row().querySelector('.host-avatar [data-symbol="briefcase.fill"]')).not.toBeNull();

  const iconInput = row().querySelector<HTMLInputElement>('input[aria-label="Icon"]')!;
  await act(async () => setInputValue(iconInput, "🦊"));
  await act(async () => row().querySelector<HTMLButtonElement>("[data-icon-save]")!.click());
  await settle();
  expect(page.provider.host.browser_profiles.find((p) => p.id === "p-work")?.icon).toBe("🦊");
  expect(row().querySelector(".host-avatar")?.textContent).toBe("🦊");

  await act(async () => row().querySelector<HTMLButtonElement>('[data-icon-preset="initial"]')!.click());
  await settle();
  expect(page.provider.host.browser_profiles.find((p) => p.id === "p-work")?.icon).toBeNull();
  page.unmount();
});

test("setting a profile as default moves the Default badge and protects the new default from deletion", async () => {
  const page = await renderPage({ path: "/settings/browserProfiles" });
  const row = (id: string) => page.container.querySelector<HTMLElement>(`[data-profile="${id}"]`)!;

  await act(async () => row("p-work").querySelector<HTMLButtonElement>(".host-toggle")!.click());
  const setDefaultButton = row("p-work").querySelector<HTMLButtonElement>("[data-set-default]")!;
  expect(setDefaultButton).not.toBeNull();
  expect(row("p-work").querySelector("[data-delete-profile]")).not.toBeNull();

  await act(async () => setDefaultButton.click());
  await settle();

  expect(ops(page.provider, "cmux.settings.browser_profiles.set_default")).toEqual([{ id: "p-work" }]);
  expect(row("p-work").querySelector("[data-default-badge]")?.textContent).toBe("Default");
  expect(row("p-default").querySelector("[data-default-badge]")).toBeNull();
  expect(row("p-work").querySelector("[data-set-default]")).toBeNull();
  expect(row("p-work").querySelector("[data-delete-profile]")).toBeNull();
  page.unmount();
});

test("deleting a profile requires inline confirmation and supports cancel before deleting", async () => {
  const page = await renderPage({ path: "/settings/browserProfiles" });
  const row = () => page.container.querySelector<HTMLElement>('[data-profile="p-work"]');

  await act(async () => row()!.querySelector<HTMLButtonElement>(".host-toggle")!.click());
  await act(async () => row()!.querySelector<HTMLButtonElement>("[data-delete-profile]")!.click());
  await settle();

  // First click opens inline confirmation and does NOT delete.
  expect(row()!.querySelector("[data-delete-confirm]")).not.toBeNull();
  expect(ops(page.provider, "cmux.settings.browser_profiles.delete")).toEqual([]);
  expect(page.provider.host.browser_profiles.some((p) => p.id === "p-work")).toBe(true);

  // Cancel closes confirmation without deleting.
  await act(async () => row()!.querySelector<HTMLButtonElement>("[data-delete-cancel]")!.click());
  expect(row()!.querySelector("[data-delete-confirm]")).toBeNull();
  expect(page.provider.host.browser_profiles.some((p) => p.id === "p-work")).toBe(true);

  // Confirming deletes the profile via the single-confirm Settings RPC (no double native sheet).
  await act(async () => row()!.querySelector<HTMLButtonElement>("[data-delete-profile]")!.click());
  await act(async () => row()!.querySelector<HTMLButtonElement>("[data-delete-confirm-button]")!.click());
  await settle();

  expect(ops(page.provider, "cmux.settings.browser_profiles.delete")).toEqual([{ id: "p-work" }]);
  expect(row()).toBeNull();
  page.unmount();
});

test("internal and test profiles are hidden by default behind a toggle", async () => {
  const page = await renderPage({
    path: "/settings/browserProfiles",
    setup: (provider) => {
      provider.setHost({
        ...provider.host,
        browser_profiles: [
          ...provider.host.browser_profiles,
          { id: "p-lab", name: "slack-lab-1", color: "grey", icon: null, is_default: false, is_internal: true, can_delete: true, source: null },
          { id: "p-e2e", name: "e2e_probe", color: "grey", icon: null, is_default: false, is_internal: true, can_delete: true, source: null },
        ],
      });
    },
  });

  expect(page.container.querySelector('[data-profile="p-lab"]')).toBeNull();
  expect(page.container.querySelector('[data-profile="p-e2e"]')).toBeNull();
  expect(page.container.querySelector("[data-profile-count]")?.textContent).toContain("2 internal hidden");

  const toggle = page.container.querySelector<HTMLButtonElement>("[data-toggle-internal-profiles]")!;
  expect(toggle.getAttribute("aria-checked")).toBe("false");
  await act(async () => toggle.click());

  expect(toggle.getAttribute("aria-checked")).toBe("true");
  expect(page.container.querySelector('[data-profile="p-lab"] [data-internal-badge]')?.textContent).toBe("Internal");
  expect(page.container.querySelector('[data-profile="p-e2e"]')).not.toBeNull();

  await act(async () => toggle.click());
  expect(page.container.querySelector('[data-profile="p-lab"]')).toBeNull();
  page.unmount();
});

test("Add Profile creates and auto-expands the new profile, staying open across edits", async () => {
  const page = await renderPage({ path: "/settings/browserProfiles" });
  expect(page.container.querySelectorAll("[data-profile]").length).toBe(2);

  await act(async () => page.container.querySelector<HTMLButtonElement>("[data-new-profile]")!.click());
  await settle();

  expect(page.container.querySelectorAll("[data-profile]").length).toBe(3);
  const created = () => page.container.querySelector<HTMLElement>('[data-profile="p-3"]')!;
  expect(created().querySelector(".host-form")).not.toBeNull();

  // First edit on the newly created profile keeps its editor open.
  await act(async () => created().querySelector<HTMLButtonElement>('[aria-label="orange"]')!.click());
  await settle();
  expect(created().querySelector(".host-form")).not.toBeNull();
  page.unmount();
});

test("deep links and Settings search land on Browser Profiles", () => {
  expect(resolveSettingsLink("rooms", "card.browserProfiles").section).toBe("browserProfiles");
  expect(resolveSettingsLink("browserProfiles", null).section).toBe("browserProfiles");
  expect(resolveSettingsLink("browser-profiles", null).section).toBe("browserProfiles");
  expect(filterPages({ query: "manage profiles" }).some((category) => category.id === "browserProfiles")).toBe(true);
  expect(filterPages({ query: "cookies" }).some((category) => category.id === "browserProfiles")).toBe(true);
});
