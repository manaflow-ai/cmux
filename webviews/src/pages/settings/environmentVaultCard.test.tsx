// Settings > Cloud > Environment (RFD 0222 (c)1, cmux#76199): the card reads the daemon's `vault-env` list,
// says how a variable differs from a secret, adds from the blank row under each list (Enter or Add), reads a
// pasted .env into rows to check before one Save, replaces a value or moves its kind from Edit, asks before
// Delete, refuses a key-shaped variable before sending (one click moves it to Secrets with what was typed), and
// is not drawn on a daemon without `vault-env-v1`. It no longer lists machine grants.
import { afterAll, expect, test } from "bun:test";
import type { MockSettingsProvider } from "./mockProvider";
import { installDom } from "./testDom";
import { installVirtualSizes } from "../../../test/support/virtualSizes";
import { settingsCardSizes } from "../../../test/support/settingsCardSizes";

const restore = installDom();
afterAll(() => restore());
// A delivery's rows are windowed (cardWindow.ts): give the page a viewport and its rows a height, as a browser would.
installVirtualSizes({ HTMLElement: globalThis.window.HTMLElement }, settingsCardSizes);
const { renderCard, settle, changeValue, click } = await import("./testing");
const { EnvironmentVaultCard } = await import("./components/EnvironmentVaultCard");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="environmentVault"]');

async function open(setup?: (provider: MockSettingsProvider) => void) {
  const page = await renderCard(
    <main className="content">
      <EnvironmentVaultCard />
    </main>,
    { setup },
  );
  await settle();
  return page;
}

const { fire } = await import("./testing");
const { ProtocolError } = await import("../../protocol/errors");

/** A paste of `text` into `element`, as the clipboard hands it over. */
async function paste(element: Element, text: string) {
  const { act } = await import("react");
  await act(async () => {
    const event = new window.Event("paste", { bubbles: true, cancelable: true });
    Object.defineProperty(event, "clipboardData", { value: { getData: () => text } });
    element.dispatchEvent(event);
  });
  await settle();
}

const addRow = (container: HTMLElement, delivery: "env" | "proxy") =>
  card(container)!.querySelector<HTMLElement>(`[data-vault-form="${delivery}"]`)!;
const field = (root: Element, name: string) => root.querySelector<HTMLInputElement>(`[data-vault-field="${name}"]`)!;

test("Variables and Secrets list what the daemon answers, say where each value goes, and draw no machine grants", async () => {
  const page = await open();
  const element = card(page.container)!;
  expect(element.querySelector('[data-vault-kind="env"]')!.textContent).toContain("Agents, scripts and logs can read");
  expect(element.querySelector('[data-vault-kind="proxy"]')!.textContent).toContain("Never put on the machine");
  const variables = element.querySelector('[data-vault-list="env"]')!;
  const secrets = element.querySelector('[data-vault-list="proxy"]')!;
  expect(variables.querySelector('[data-vault-entry="NODE_ENV"]')).not.toBeNull();
  expect(secrets.querySelector('[data-vault-entry="GITHUB_TOKEN"]')!.textContent).toContain("api.github.com");
  expect(secrets.querySelector('[data-vault-entry="STRIPE_SECRET_KEY"]')!.textContent).toContain(
    "Not sent to any host yet",
  );
  // The daemon still answers grants; the card no longer shows them (cmux#76199).
  expect(page.provider.vault.grants.length).toBeGreaterThan(0);
  expect(element.querySelector('[data-vault-list="grants"]')).toBeNull();
  expect(element.textContent).not.toContain("Machines with access");
  expect(element.textContent).not.toContain("mac-studio");
  // Graceful web swaps never serialize typed or revealed vault inputs into sessionStorage (swapHandoff.ts).
  expect(element.hasAttribute("data-cmux-sensitive")).toBe(true);
  page.unmount();
});

test("the blank Variables row adds on Enter, shows what is typed, and empties for the next one", async () => {
  const page = await open();
  const row = () => addRow(page.container, "env");
  await changeValue(field(row(), "name"), "API_BASE_URL");
  expect(field(row(), "value").type).toBe("text");
  await changeValue(field(row(), "value"), "https://api.example.com");
  await fire(field(row(), "value"), "keydown", { key: "Enter" });
  expect(page.provider.vaultRuns.at(-1)).toEqual({
    action: "set",
    params: { name: "API_BASE_URL", value: "https://api.example.com", delivery: "env" },
  });
  const entry = card(page.container)!.querySelector('[data-vault-list="env"] [data-vault-entry="API_BASE_URL"]')!;
  expect(entry.textContent).not.toContain("api.example.com");
  expect(field(row(), "name").value).toBe("");
  expect(field(row(), "value").value).toBe("");
  page.unmount();
});

test("the blank Secrets row masks the value until Show, and sends set with proxy delivery and the hosts", async () => {
  const page = await open();
  const row = () => addRow(page.container, "proxy");
  await changeValue(field(row(), "name"), "OPENAI_API_KEY");
  await changeValue(field(row(), "value"), "sk-test");
  expect(field(row(), "value").type).toBe("password");
  await click(row().querySelector('[data-vault="reveal"]')!);
  expect(field(row(), "value").type).toBe("text");
  await click(row().querySelector('[data-vault="reveal"]')!);
  expect(field(row(), "value").type).toBe("password");
  await changeValue(field(row(), "hosts"), "api.openai.com, *.openai.com");
  await click(row().querySelector('[data-vault="add"]')!);
  expect(page.provider.vaultRuns.at(-1)).toEqual({
    action: "set",
    params: {
      name: "OPENAI_API_KEY",
      value: "sk-test",
      delivery: "proxy",
      allowedHosts: ["api.openai.com", "*.openai.com"],
    },
  });
  const entry = card(page.container)!.querySelector('[data-vault-list="proxy"] [data-vault-entry="OPENAI_API_KEY"]')!;
  expect(entry.textContent).not.toContain("sk-test");
  page.unmount();
});

test("a saved name's add button reads Replace", async () => {
  const page = await open();
  const row = addRow(page.container, "env");
  expect(row.querySelector('[data-vault="add"]')!.textContent).toContain("Add");
  await changeValue(field(row, "name"), "NODE_ENV");
  expect(addRow(page.container, "env").querySelector('[data-vault="add"]')!.textContent).toContain("Replace");
  page.unmount();
});

test("a key-shaped variable is flagged as typed and refused before sending; Add as Secret carries the name and value", async () => {
  const page = await open();
  const before = page.provider.vaultRuns.length;
  await changeValue(field(addRow(page.container, "env"), "name"), "ANTHROPIC_API_KEY");
  expect(addRow(page.container, "env").querySelector('[data-vault-hint="keyShaped"]')!.textContent).toContain(
    "ANTHROPIC_API_KEY looks like a key",
  );
  await changeValue(field(addRow(page.container, "env"), "value"), "typed-once");
  await click(addRow(page.container, "env").querySelector('[data-vault="add"]')!);
  expect(page.provider.vaultRuns.length).toBe(before);
  const refusal = card(page.container)!.querySelector('[data-vault-failure="keyShaped"]')!;
  await click(refusal.querySelector('[data-vault="useSecret"]')!);
  const secretRow = addRow(page.container, "proxy");
  expect(field(secretRow, "name").value).toBe("ANTHROPIC_API_KEY");
  expect(field(secretRow, "value").value).toBe("typed-once");
  // The Variables row lets go of what moved: the value is no longer there in plain text.
  expect(field(addRow(page.container, "env"), "name").value).toBe("");
  expect(field(addRow(page.container, "env"), "value").value).toBe("");
  expect(card(page.container)!.querySelector('[data-vault-failure="keyShaped"]')).toBeNull();
  page.unmount();
});

test("a .env pasted into a Name field is read into rows to check, values never drawn, then saved in one go", async () => {
  const page = await open();
  const text = [
    "# web/.env.local",
    "NODE_ENV=production",
    "export API_BASE_URL='https://api.example.com'",
    "OPENAI_API_KEY=sk-pasted",
    "BAD-NAME=x",
  ].join("\n");
  await paste(field(addRow(page.container, "env"), "name"), text);
  const panel = () => card(page.container)!.querySelector<HTMLElement>("[data-vault-import]")!;
  const entry = (name: string) => panel().querySelector<HTMLElement>(`[data-vault-import-entry="${name}"]`)!;
  expect(panel().textContent).not.toContain("sk-pasted");
  expect(panel().textContent).not.toContain("production");
  expect(entry("NODE_ENV").textContent).toContain("Replaces the saved value");
  expect(entry("BAD-NAME").querySelector<HTMLInputElement>('input[type="checkbox"]')!.checked).toBe(false);
  expect(entry("OPENAI_API_KEY").hasAttribute("data-included")).toBe(true);
  // The new secret asks for its hosts; saved ones keep theirs.
  await changeValue(field(panel(), "hosts"), "api.openai.com");
  const before = page.provider.vaultRuns.length;
  await click(panel().querySelector('[data-vault="save"]')!);
  expect(page.provider.vaultRuns.slice(before)).toEqual([
    { action: "set", params: { name: "NODE_ENV", value: "production", delivery: "env" } },
    { action: "set", params: { name: "API_BASE_URL", value: "https://api.example.com", delivery: "env" } },
    {
      action: "set",
      params: { name: "OPENAI_API_KEY", value: "sk-pasted", delivery: "proxy", allowedHosts: ["api.openai.com"] },
    },
  ]);
  expect(card(page.container)!.querySelector("[data-vault-import]")).toBeNull();
  expect(
    card(page.container)!.querySelector('[data-vault-list="proxy"] [data-vault-entry="OPENAI_API_KEY"]'),
  ).not.toBeNull();
  page.unmount();
});

test("Import .env reads typed text; a refused line stays with its reason and the rest are saved", async () => {
  const page = await open((provider) => {
    const original = (provider as unknown as { runVault: (run: unknown) => unknown }).runVault.bind(provider);
    (provider as unknown as { runVault: (run: { params: { name: string } }) => unknown }).runVault = (run) => {
      if (run.params.name === "SHLVL_COPY") throw new ProtocolError("vault.invalid_name", "reserved");
      return original(run);
    };
  });
  await click(card(page.container)!.querySelector('[data-vault="import"]')!);
  const panel = () => card(page.container)!.querySelector<HTMLElement>("[data-vault-import]")!;
  const box = () => panel().querySelector<HTMLTextAreaElement>('[data-vault-field="dotenv"]');
  await changeValue(box()!, "not a dotenv");
  await click(panel().querySelector('[data-vault="read"]')!);
  expect(panel().textContent).toContain("No KEY=value lines found yet.");
  // A half-typed line is not read as one: the box stays until the person reads it.
  await changeValue(box()!, "REGION=");
  expect(box()).not.toBeNull();
  await changeValue(box()!, "REGION=us-east-1\nSHLVL_COPY=2");
  expect(box()).not.toBeNull();
  await click(panel().querySelector('[data-vault="read"]')!);
  expect(box()).toBeNull();
  await click(panel().querySelector('[data-vault="save"]')!);
  expect(card(page.container)!.querySelector('[data-vault-entry="REGION"]')).not.toBeNull();
  expect(panel().querySelector('[data-vault-import-entry="REGION"]')).toBeNull();
  expect(panel().querySelector('[data-vault-import-entry="SHLVL_COPY"] [role="alert"]')!.textContent).toContain(
    "Use letters, digits and underscores.",
  );
  page.unmount();
});

test("Edit replaces a value with its policy in one set, or moves only the policy; Delete asks first", async () => {
  const page = await open();
  const entry = () => card(page.container)!.querySelector<HTMLElement>('[data-vault-entry="STRIPE_SECRET_KEY"]');
  await click(entry()!.querySelector('[data-vault-action="edit"]')!);
  let form = entry()!.querySelector<HTMLElement>('[data-vault-policy="STRIPE_SECRET_KEY"]')!;
  await changeValue(field(form, "hosts"), "api.stripe.com");
  await click(form.querySelector('[data-vault="save"]')!);
  expect(page.provider.vaultRuns.at(-1)).toEqual({
    action: "policy",
    params: { name: "STRIPE_SECRET_KEY", delivery: "proxy", allowedHosts: ["api.stripe.com"] },
  });
  expect(entry()!.textContent).toContain("api.stripe.com");
  await click(entry()!.querySelector('[data-vault-action="edit"]')!);
  form = entry()!.querySelector<HTMLElement>('[data-vault-policy="STRIPE_SECRET_KEY"]')!;
  expect(field(form, "value").type).toBe("password");
  await changeValue(field(form, "value"), "sk_live_new");
  await click(form.querySelector('[data-vault="save"]')!);
  expect(page.provider.vaultRuns.at(-1)).toEqual({
    action: "set",
    params: { name: "STRIPE_SECRET_KEY", value: "sk_live_new", delivery: "proxy", allowedHosts: ["api.stripe.com"] },
  });
  const before = page.provider.vaultRuns.length;
  await click(entry()!.querySelector('[data-vault-action="delete"]')!);
  expect(page.provider.vaultRuns.length).toBe(before);
  await click(entry()!.querySelector('[data-vault-action="confirmDelete"]')!);
  expect(page.provider.vaultRuns.at(-1)).toEqual({ action: "rm", params: { name: "STRIPE_SECRET_KEY" } });
  expect(entry()).toBeNull();
  page.unmount();
});

test("replacing a saved secret's value from either add row keeps it a secret with its hosts", async () => {
  const page = await open();
  await changeValue(field(addRow(page.container, "proxy"), "name"), "GITHUB_TOKEN");
  await changeValue(field(addRow(page.container, "proxy"), "value"), "ghp_new");
  await click(addRow(page.container, "proxy").querySelector('[data-vault="add"]')!);
  expect(page.provider.vaultRuns.at(-1)).toEqual({
    action: "set",
    params: { name: "GITHUB_TOKEN", value: "ghp_new", delivery: "proxy" },
  });
  expect(card(page.container)!.querySelector('[data-vault-entry="GITHUB_TOKEN"]')!.textContent).toContain(
    "api.github.com",
  );
  // A saved secret whose name is not key-shaped, retyped under Variables, is never put on the machine.
  page.provider.vault = {
    ...page.provider.vault,
    entries: [
      ...page.provider.vault.entries,
      { name: "DATABASE_URL", revision: 1, updatedAt: 0, delivery: "proxy", allowedHosts: ["db.example.com"] },
    ],
  };
  await click(card(page.container)!.querySelector('[data-vault="refresh"]')!);
  await changeValue(field(addRow(page.container, "env"), "name"), "DATABASE_URL");
  await changeValue(field(addRow(page.container, "env"), "value"), "postgres://new");
  await click(addRow(page.container, "env").querySelector('[data-vault="add"]')!);
  expect(page.provider.vaultRuns.at(-1)).toEqual({
    action: "set",
    params: { name: "DATABASE_URL", value: "postgres://new" },
  });
  expect(
    card(page.container)!.querySelector('[data-vault-list="proxy"] [data-vault-entry="DATABASE_URL"]'),
  ).not.toBeNull();
  page.unmount();
});

test("a multi-line value that is not a .env (a PEM key) pastes as the value", async () => {
  const page = await open();
  const pem = "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBg==\nabc123XYZ==\n-----END PRIVATE KEY-----";
  const value = field(addRow(page.container, "proxy"), "value");
  const { act } = await import("react");
  let prevented = false;
  await act(async () => {
    const event = new window.Event("paste", { bubbles: true, cancelable: true });
    Object.defineProperty(event, "clipboardData", { value: { getData: () => pem } });
    value.dispatchEvent(event);
    prevented = event.defaultPrevented;
  });
  await settle();
  expect(prevented).toBe(false);
  expect(card(page.container)!.querySelector("[data-vault-import]")).toBeNull();
  page.unmount();
});

test("a daemon refusal reads as its own sentence", async () => {
  const page = await open();
  await changeValue(field(addRow(page.container, "env"), "name"), "9BAD");
  await changeValue(field(addRow(page.container, "env"), "value"), "x");
  await click(addRow(page.container, "env").querySelector('[data-vault="add"]')!);
  expect(card(page.container)!.querySelector('[role="alert"]')!.textContent).toContain(
    "Use letters, digits and underscores.",
  );
  expect(field(addRow(page.container, "env"), "name").value).toBe("9BAD");
  page.unmount();
});

test("a daemon without vault-env-v1 draws no card; signed out explains", async () => {
  const unsupported = await open((provider) => {
    provider.vault = { available: true, unsupported: true, entries: [], grants: [] };
  });
  expect(card(unsupported.container)).toBeNull();
  unsupported.unmount();
  const signedOut = await open((provider) => {
    provider.vault = { available: false, unsupported: false, entries: [], grants: [] };
  });
  expect(card(signedOut.container)!.querySelector("[data-vault-unavailable]")!.textContent).toContain("Sign in");
  signedOut.unmount();
});

test("the vault's 512 entries mount only the rows near the page's viewport, the first and last kept", async () => {
  const page = await open((provider) => {
    const entries = Array.from({ length: 512 }, (_, index) => ({
      name: `VAR_${String(index).padStart(3, "0")}`,
      revision: 1,
      updatedAt: Date.UTC(2026, 10, 20),
      delivery: "env" as const,
      allowedHosts: [],
    }));
    provider.vault = { ...provider.vault, entries };
  });
  const variables = card(page.container)!.querySelector('[data-vault-list="env"]')!;
  const mounted = variables.querySelectorAll("[data-vault-entry]");
  // An 800 px page of 64 px rows with 12 rows of overscan each side, plus the kept last row.
  expect(mounted.length).toBeGreaterThan(0);
  expect(mounted.length).toBeLessThanOrEqual(Math.ceil(800 / 64) + 2 * 12 + 2);
  expect(variables.querySelector('[data-vault-entry="VAR_000"]')).not.toBeNull();
  expect(variables.querySelector('[data-vault-entry="VAR_511"]')).not.toBeNull();
  page.unmount();
});
