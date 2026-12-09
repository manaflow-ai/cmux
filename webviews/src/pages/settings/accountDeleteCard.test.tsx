// Settings > Accounts > Delete Account: one click never deletes. Delete Account… only opens the panel; Delete My
// Account stays disabled until DELETE is typed; the app's dialog decides last (the mock's `accountDeleteApproves`),
// and saying no there deletes nothing.
import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderCard } = await import("./testing");
const { AccountDeleteCard } = await import("./components/AccountDeleteCard");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="accountDelete"]')!;
const deletes = (log: Array<{ op: string }>) => log.filter((call) => call.op === "cmux.settings.account.delete");
const action = (container: HTMLElement, name: string) =>
  card(container).querySelector<HTMLButtonElement>(`[data-account-delete-action="${name}"]`);

async function type(container: HTMLElement, text: string) {
  const field = card(container).querySelector<HTMLInputElement>("[data-account-delete-field]")!;
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(field), "value")!.set!;
    setter.call(field, text);
    field.dispatchEvent(new Event("input", { bubbles: true }));
  });
}

test("the first click only opens the panel, which names what goes; nothing is sent", async () => {
  const page = await renderCard(<AccountDeleteCard />);
  expect(card(page.container).dataset.accountDelete).toBe("closed");
  await act(async () => action(page.container, "open")!.click());
  expect(card(page.container).dataset.accountDelete).toBe("open");
  expect(card(page.container).querySelectorAll("[data-account-delete-items] li").length).toBe(6);
  expect(deletes(page.provider.log)).toEqual([]);
  page.unmount();
});

test("Delete My Account stays disabled until DELETE is typed exactly", async () => {
  const page = await renderCard(<AccountDeleteCard />);
  await act(async () => action(page.container, "open")!.click());
  expect(action(page.container, "confirm")!.disabled).toBe(true);
  await type(page.container, "delete");
  expect(action(page.container, "confirm")!.disabled).toBe(true);
  await act(async () => action(page.container, "confirm")!.click());
  expect(deletes(page.provider.log)).toEqual([]);
  await type(page.container, "DELETE");
  expect(action(page.container, "confirm")!.disabled).toBe(false);
  page.unmount();
});

test("typed and approved on the dialog: the account is deleted and the card says so", async () => {
  const page = await renderCard(<AccountDeleteCard />);
  await act(async () => action(page.container, "open")!.click());
  await type(page.container, "DELETE");
  await act(async () => action(page.container, "confirm")!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(deletes(page.provider.log).length).toBe(1);
  expect((deletes(page.provider.log)[0] as { params?: unknown }).params).toEqual({ confirmation: "DELETE" });
  expect(page.provider.accountDeleted).toBe(true);
  expect(card(page.container).dataset.accountDelete).toBe("done");
  page.unmount();
});

test("declined on the dialog: nothing is deleted and the panel stays open", async () => {
  const page = await renderCard(<AccountDeleteCard />, {
    setup: (provider) => void (provider.accountDeleteApproves = false),
  });
  await act(async () => action(page.container, "open")!.click());
  await type(page.container, "DELETE");
  await act(async () => action(page.container, "confirm")!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(page.provider.accountDeleted).toBe(false);
  expect(card(page.container).dataset.accountDelete).toBe("open");
  page.unmount();
});

test("a refused deletion shows why and keeps the panel", async () => {
  const page = await renderCard(<AccountDeleteCard />, {
    mock: { failing: { "cmux.settings.account.delete": "not_signed_in" } },
  });
  await act(async () => action(page.container, "open")!.click());
  await type(page.container, "DELETE");
  await act(async () => action(page.container, "confirm")!.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  expect(card(page.container).querySelector("[data-account-delete-failed]")).not.toBeNull();
  expect(card(page.container).dataset.accountDelete).toBe("failed");
  page.unmount();
});
