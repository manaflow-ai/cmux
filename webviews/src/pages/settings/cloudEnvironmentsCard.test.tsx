// Settings > Cloud > Cloud Environments: the page reads the host's environments when the card
// opens, draws each with its localized status (a failed build with its log), and sends Add, Edit,
// Build, Delete and Refresh as `cmux.settings.environments.run`. Off the cmux-next Cloud path the card
// explains instead of listing.
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import type { MockSettingsProvider } from "./mockProvider";
import type { CloudEnvironmentRow } from "./ops";
import { installDom } from "./testDom";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, changeValue, click } = await import("./testing");

const card = (container: HTMLElement) => container.querySelector<HTMLElement>('[data-card="cloudEnvironments"]')!;

async function open(setup?: (provider: MockSettingsProvider) => void) {
  const page = await renderPage({ path: "/settings/cloud", setup });
  await settle();
  return page;
}

test("the card lists each environment with its status and reads again when it opens", async () => {
  const page = await open();
  const element = card(page.container);
  expect(page.provider.environmentRuns[0]).toEqual({ action: "refresh" });
  const header = element.querySelector(".group-header")!;
  expect(header.querySelector('[data-environments="add"]')?.textContent).toBe("Add environment");
  const refresh = header.querySelector('[data-environments="refresh"]');
  expect(refresh?.getAttribute("aria-label")).toBe("Refresh");
  expect(refresh?.getAttribute("title")).toBe("Refresh");
  const web = element.querySelector<HTMLElement>('[data-environment="env_00000000000000000001"]')!;
  expect(web.querySelector("[data-environment-status]")!.textContent).toContain("Ready");
  expect(web.textContent).toContain("manaflow-ai/cmux@feat-cmux-next");
  // A ready environment has nothing to build.
  expect(web.querySelector<HTMLButtonElement>('[data-environment-action="build"]')!.disabled).toBe(true);
  const api = element.querySelector<HTMLElement>('[data-environment="env_00000000000000000002"]')!;
  expect(api.querySelector("[data-environment-status]")!.textContent).toContain("Build failed");
  expect(api.textContent).toContain("setup exited 3");
  expect(api.querySelector("[data-environment-log]")!.textContent).toContain("lockfile mismatch");
  page.unmount();
});

test("Build and Delete send one run each and the list follows the host", async () => {
  const page = await open();
  const element = card(page.container);
  await click(
    element.querySelector<HTMLButtonElement>(
      '[data-environment="env_00000000000000000002"] [data-environment-action="build"]',
    )!,
  );
  await settle();
  expect(page.provider.environmentRuns).toContainEqual({ action: "build", id: "env_00000000000000000002" });
  expect(
    card(page.container).querySelector('[data-environment="env_00000000000000000002"] [data-environment-status]')!
      .textContent,
  ).toContain("Building");
  await click(
    card(page.container).querySelector<HTMLButtonElement>(
      '[data-environment="env_00000000000000000001"] [data-environment-action="delete"]',
    )!,
  );
  await settle();
  expect(page.provider.environmentRuns).toContainEqual({ action: "delete", id: "env_00000000000000000001" });
  expect(card(page.container).querySelector('[data-environment="env_00000000000000000001"]')).toBeNull();
  page.unmount();
});

test("Add Environment saves the typed name, repository and setup command", async () => {
  const page = await open();
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="add"]')!);
  const form = () => card(page.container).querySelector<HTMLElement>("[data-environments-form]")!;
  await changeValue(form().querySelector<HTMLInputElement>('[data-environment-field="name"]')!, "docs");
  await changeValue(form().querySelector<HTMLInputElement>('[data-environment-field="repo"]')!, "octo/docs");
  await changeValue(form().querySelector<HTMLTextAreaElement>('[data-environment-field="setup"]')!, "npm ci");
  await click(form().querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  await settle();
  expect(page.provider.environmentRuns).toContainEqual({
    action: "save",
    name: "docs",
    repo: "octo/docs",
    setup_script: "npm ci",
  });
  expect(card(page.container).textContent).toContain("docs");
  expect(card(page.container).querySelector("[data-environments-form]")).toBeNull();
  page.unmount();
});

test("Edit opens the environment with its script and variables and saves only what changed", async () => {
  const page = await open();
  const row = () => card(page.container).querySelector<HTMLElement>('[data-environment="env_00000000000000000001"]')!;
  await click(row().querySelector<HTMLButtonElement>('[data-environment-action="edit"]')!);
  const form = () => row().querySelector<HTMLElement>("[data-environments-form]")!;
  expect(form().querySelector<HTMLInputElement>('[data-environment-field="name"]')!.value).toBe("web");
  expect(form().querySelector<HTMLTextAreaElement>('[data-environment-field="setup"]')!.value).toBe(
    "cd web && bun install",
  );
  const values = () =>
    [...form().querySelectorAll<HTMLInputElement>('[data-variable-field="value"]')].map((input) => input.value);
  expect(values()).toEqual(["development", "openai"]);
  // A two-line script and one more plain variable.
  await changeValue(
    form().querySelector<HTMLTextAreaElement>('[data-environment-field="setup"]')!,
    "cd web\nbun install",
  );
  await click(form().querySelector<HTMLButtonElement>('[data-environment-action="add-variable"]')!);
  const added = form().querySelector<HTMLElement>('[data-environment-variable="2"]')!;
  await changeValue(added.querySelector<HTMLInputElement>('[data-variable-field="name"]')!, "PORT");
  await changeValue(added.querySelector<HTMLInputElement>('[data-variable-field="value"]')!, "3000");
  await click(form().querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  await settle();
  expect(page.provider.environmentRuns).toContainEqual({
    action: "save",
    id: "env_00000000000000000001",
    setup_script: "cd web\nbun install",
    env: [
      { name: "NODE_ENV", value: "development" },
      { name: "OPENAI_API_KEY", secret: "openai" },
      { name: "PORT", value: "3000" },
    ],
  });
  // The edited inputs made the built snapshot stale, and the form closed.
  expect(row().querySelector("[data-environment-status]")!.textContent).toContain("Changed since the last build");
  expect(row().querySelector("[data-environments-form]")).toBeNull();
  page.unmount();
});

test("a rename alone sends only the name, and Cancel sends nothing", async () => {
  const page = await open();
  const row = () => card(page.container).querySelector<HTMLElement>('[data-environment="env_00000000000000000001"]')!;
  await click(row().querySelector<HTMLButtonElement>('[data-environment-action="edit"]')!);
  await click(row().querySelector<HTMLButtonElement>('[data-environments="cancel"]')!);
  expect(row().querySelector("[data-environments-form]")).toBeNull();
  const runs = page.provider.environmentRuns.length;
  await click(row().querySelector<HTMLButtonElement>('[data-environment-action="edit"]')!);
  const form = row().querySelector<HTMLElement>("[data-environments-form]")!;
  await changeValue(form.querySelector<HTMLInputElement>('[data-environment-field="name"]')!, "web app");
  await click(form.querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  await settle();
  expect(page.provider.environmentRuns.slice(runs)[0]).toEqual({
    action: "save",
    id: "env_00000000000000000001",
    name: "web app",
  });
  expect(row().querySelector("[data-environment-status]")!.textContent).toContain("Ready");
  page.unmount();
});

test("a refresh while Edit is open never sends a teammate's newer fields back", async () => {
  // Both ways: the teammate edits the script and this person renames, then the reverse below.
  const page = await open();
  const row = () => card(page.container).querySelector<HTMLElement>('[data-environment="env_00000000000000000001"]')!;
  await click(row().querySelector<HTMLButtonElement>('[data-environment-action="edit"]')!);
  // A teammate changes the script; the list reads it again under the open form.
  page.provider.environments = {
    ...page.provider.environments,
    environments: page.provider.environments.environments.map((entry) =>
      entry.id === "env_00000000000000000001" ? { ...entry, setup_script: "pnpm install" } : entry,
    ),
  };
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="refresh"]')!);
  await settle();
  const runs = page.provider.environmentRuns.length;
  const form = row().querySelector<HTMLElement>("[data-environments-form]")!;
  await changeValue(form.querySelector<HTMLInputElement>('[data-environment-field="name"]')!, "web app");
  await click(form.querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  await settle();
  expect(page.provider.environmentRuns.slice(runs)[0]).toEqual({
    action: "save",
    id: "env_00000000000000000001",
    name: "web app",
  });
  page.unmount();
});

test("a script edit under a teammate's rename never sends the old name", async () => {
  const page = await open();
  const row = () => card(page.container).querySelector<HTMLElement>('[data-environment="env_00000000000000000001"]')!;
  await click(row().querySelector<HTMLButtonElement>('[data-environment-action="edit"]')!);
  page.provider.environments = {
    ...page.provider.environments,
    environments: page.provider.environments.environments.map((entry) =>
      entry.id === "env_00000000000000000001" ? { ...entry, name: "frontend" } : entry,
    ),
  };
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="refresh"]')!);
  await settle();
  const runs = page.provider.environmentRuns.length;
  const form = row().querySelector<HTMLElement>("[data-environments-form]")!;
  await changeValue(form.querySelector<HTMLTextAreaElement>('[data-environment-field="setup"]')!, "bun ci");
  await click(form.querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  await settle();
  expect(page.provider.environmentRuns.slice(runs)[0]).toEqual({
    action: "save",
    id: "env_00000000000000000001",
    setup_script: "bun ci",
  });
  expect(row().querySelector(".row-title")!.textContent).toBe("frontend");
  page.unmount();
});

test("a variable edited and restored is unchanged, whatever the host's key order", async () => {
  const id = "env_00000000000000000001";
  // The host may send a variable's keys in either order.
  const page = await open((provider) => {
    provider.environments = {
      ...provider.environments,
      environments: provider.environments.environments.map((entry) =>
        entry.id === id
          ? {
              ...entry,
              env: [
                { value: "development", name: "NODE_ENV" },
                { secret: "openai", name: "OPENAI_API_KEY" },
              ],
            }
          : entry,
      ),
    };
  });
  const row = () => card(page.container).querySelector<HTMLElement>(`[data-environment="${id}"]`)!;
  await click(row().querySelector<HTMLButtonElement>('[data-environment-action="edit"]')!);
  const value = () =>
    row()
      .querySelector<HTMLElement>('[data-environment-variable="0"]')!
      .querySelector<HTMLInputElement>('[data-variable-field="value"]')!;
  await changeValue(value(), "production");
  await changeValue(value(), "development");
  // A teammate changes the secret's vault item; the list reads it again under the open form.
  page.provider.environments = {
    ...page.provider.environments,
    environments: page.provider.environments.environments.map((entry) =>
      entry.id === id
        ? {
            ...entry,
            env: [
              { name: "NODE_ENV", value: "development" },
              { name: "OPENAI_API_KEY", secret: "openai-team" },
            ],
          }
        : entry,
    ),
  };
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="refresh"]')!);
  await settle();
  const runs = page.provider.environmentRuns.length;
  const form = row().querySelector<HTMLElement>("[data-environments-form]")!;
  await changeValue(form.querySelector<HTMLInputElement>('[data-environment-field="name"]')!, "web app");
  await click(form.querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  await settle();
  expect(page.provider.environmentRuns.slice(runs)[0]).toEqual({ action: "save", id, name: "web app" });
  page.unmount();
});

test("off the cmux-next Cloud path the card explains and lists nothing", async () => {
  const page = await open((provider) => {
    provider.environments = { available: false, loading: false, environments: [], error: null };
  });
  const element = card(page.container);
  expect(element.querySelector("[data-environments-unavailable]")).not.toBeNull();
  expect(element.querySelector("[data-environment]")).toBeNull();
  await act(async () => {});
  page.unmount();
});

test.each([true, false])(
  "unsupported environments hide actions and the internal operation id (typed: %s)",
  async (typed) => {
    const page = await open((provider) => {
      provider.environments = {
        available: !typed,
        unsupported: typed,
        loading: false,
        environments: [],
        error: typed ? null : "cloud.environment.list is not available yet",
      };
    });
    const element = card(page.container);
    expect(element.textContent).toContain("Environments aren't available in this version yet.");
    expect(element.textContent).not.toContain("cloud.environment.list");
    expect(element.querySelector("button")).toBeNull();
    expect(element.querySelector("[role=alert]")).toBeNull();
    page.unmount();
  },
);

test("a failed environments list offers retry in the card and keeps diagnostic text out of the page", async () => {
  const page = await open((provider) => {
    provider.environments = { ...provider.environments, environments: [], error: "owner.unreachable" };
  });
  const element = card(page.container);
  expect(element.querySelector("[role=alert]")?.textContent).toBe("Couldn't load environments.");
  expect(element.textContent).not.toContain("owner.unreachable");
  const retry = [...element.querySelectorAll("button")].find((button) => button.textContent === "Try again")!;
  page.provider.environments = { ...page.provider.environments, error: null };
  // The page's Default Image menu reads the list on open too (#51769: each read lets the host rebuild a
  // stale Default Image), so count from before the retry: Try again sends one refresh.
  const before = page.provider.environmentRuns.length;
  await click(retry);
  expect(page.provider.environmentRuns.slice(before)).toEqual([{ action: "refresh" }]);
  expect(element.querySelector("[role=alert]")).toBeNull();
  expect(element.querySelector("[data-environments-empty]")).not.toBeNull();
  page.unmount();
});

// https://github.com/manaflow-ai/cmux/issues/66913: a .env pasted into a variable's name fills one
// row per pair, as Vercel's Environment Variables page does, and the kind picker is drawn as a
// row-height `ui-btn` like the fields beside it, not a bare square-cornered bezel.
test("a .env pasted into a variable name fills one row per KEY=value and saves them", async () => {
  const page = await open();
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="add"]')!);
  const form = () => card(page.container).querySelector<HTMLElement>("[data-environments-form]")!;
  await changeValue(form().querySelector<HTMLInputElement>('[data-environment-field="name"]')!, "api");
  await click(form().querySelector<HTMLButtonElement>('[data-environment-action="add-variable"]')!);
  const kind = form().querySelector<HTMLElement>('[data-environment-variable="0"] .ui-select-button')!;
  expect(kind.classList.contains("ui-btn")).toBe(true);
  const name = form().querySelector<HTMLInputElement>('[data-environment-variable="0"] [data-variable-field="name"]')!;
  const paste = new window.Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(paste, "clipboardData", {
    value: {
      getData: () => '# local\nexport NODE_ENV=production\nPORT="3000" # web\n\nDATABASE_URL=postgres://u:p@h/db?x=1\n',
    },
  });
  await act(async () => {
    name.dispatchEvent(paste);
  });
  expect(paste.defaultPrevented).toBe(true);
  const fields = (field: string) =>
    [...form().querySelectorAll<HTMLInputElement>(`[data-variable-field="${field}"]`)].map((input) => input.value);
  expect(fields("name")).toEqual(["NODE_ENV", "PORT", "DATABASE_URL"]);
  expect(fields("value")).toEqual(["production", "3000", "postgres://u:p@h/db?x=1"]);
  await click(form().querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  await settle();
  expect(page.provider.environmentRuns).toContainEqual({
    action: "save",
    name: "api",
    repo: "",
    setup_script: "",
    env: [
      { name: "NODE_ENV", value: "production" },
      { name: "PORT", value: "3000" },
      { name: "DATABASE_URL", value: "postgres://u:p@h/db?x=1" },
    ],
  });
  page.unmount();
});

// https://github.com/manaflow-ai/cmux/issues/74463: environments of the composer's store (`env_` and 24 hex) read
// "Not built" forever, Build did nothing for one without a repository, a secret could not be given a value or the
// host it is sent to, and a refused Save hid the server's reason.
const EDITOR_ID = "env_0000000000000000000000aa";
const editorRow = (fields: Partial<CloudEnvironmentRow> = {}): CloudEnvironmentRow => ({
  id: EDITOR_ID,
  name: "agents",
  repo: null,
  setup_script: "bun install",
  env: [
    { name: "WORD", value: "plain" },
    { name: "OPENAI_API_KEY", secret: "OPENAI_API_KEY", hosts: ["api.openai.com"] },
  ],
  status: "on_start",
  error: null,
  log_tail: null,
  ...fields,
});
const withEditorRow = (row: CloudEnvironmentRow) => (provider: MockSettingsProvider) => {
  provider.environments = { ...provider.environments, environments: [row] };
};

test.each(["on_start", "unbuilt"] as const)(
  "an environment without a repository says it sets up on each machine and offers no Build (host says %s)",
  async (status) => {
    const page = await open(withEditorRow(editorRow({ status })));
    const row = card(page.container).querySelector<HTMLElement>(`[data-environment="${EDITOR_ID}"]`)!;
    expect(row.querySelector("[data-environment-status]")!.textContent).toContain("Sets up on each new machine");
    expect(row.querySelector('[data-environment-action="build"]')).toBeNull();
    page.unmount();
  },
);

test("a refused Save shows the server's reason after the card's words, and a bare code stays out", async () => {
  const page = await open((provider) => {
    provider.environmentSaveRefusal = "Secrets need a network proxy, which this deployment has not configured.";
  });
  await click(card(page.container).querySelector<HTMLButtonElement>('[data-environments="add"]')!);
  const form = () => card(page.container).querySelector<HTMLElement>("[data-environments-form]")!;
  await changeValue(form().querySelector<HTMLInputElement>('[data-environment-field="name"]')!, "docs");
  await click(form().querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  await settle();
  const alert = () => card(page.container).querySelector("[role=alert]")!.textContent;
  expect(alert()).toBe(
    "Couldn't save the environment. Secrets need a network proxy, which this deployment has not configured.",
  );
  page.provider.environmentSaveRefusal = "cloud_environment.network_proxy_unavailable";
  await click(form().querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  await settle();
  expect(alert()).toBe("Couldn't save the environment.");
  page.unmount();
});

test("a stored secret keeps its value unless retyped, and a new value or host is written as a secret", async () => {
  const page = await open(withEditorRow(editorRow()));
  const row = () => card(page.container).querySelector<HTMLElement>(`[data-environment="${EDITOR_ID}"]`)!;
  await click(row().querySelector<HTMLButtonElement>('[data-environment-action="edit"]')!);
  const form = () => row().querySelector<HTMLElement>("[data-environments-form]")!;
  const secret = () => form().querySelector<HTMLElement>('[data-environment-variable="1"]')!;
  expect(secret().getAttribute("data-variable-kind")).toBe("secret");
  const value = () => secret().querySelector<HTMLInputElement>('[data-variable-field="value"]')!;
  // The stored value is never read back; its hosts are.
  expect(value().type).toBe("password");
  expect(value().value).toBe("");
  expect(value().placeholder).toBe("Saved; type to replace");
  expect(secret().querySelector<HTMLInputElement>('[data-variable-field="hosts"]')!.value).toBe("api.openai.com");
  expect(secret().querySelector<HTMLInputElement>('[data-variable-field="name"]')!.readOnly).toBe(true);

  // A rename keeps the secret as it is: nothing about it is sent.
  await changeValue(form().querySelector<HTMLInputElement>('[data-environment-field="name"]')!, "agents 2");
  await click(form().querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  await settle();
  expect(page.provider.environmentRuns.at(-1)).toEqual({ action: "save", id: EDITOR_ID, name: "agents 2" });

  await click(row().querySelector<HTMLButtonElement>('[data-environment-action="edit"]')!);
  await changeValue(value(), "sk-new");
  await changeValue(
    secret().querySelector<HTMLInputElement>('[data-variable-field="hosts"]')!,
    "api.openai.com, API.example.com",
  );
  await click(form().querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  await settle();
  expect(page.provider.environmentRuns.at(-1)).toEqual({
    action: "save",
    id: EDITOR_ID,
    secrets: [{ name: "OPENAI_API_KEY", value: "sk-new", hosts: ["api.openai.com", "api.example.com"] }],
  });
  expect(row().querySelector("[data-environments-form]")).toBeNull();
  page.unmount();
});

test("a Save the store would refuse says why in the form and sends nothing", async () => {
  const page = await open(withEditorRow(editorRow({ env: [] })));
  const row = () => card(page.container).querySelector<HTMLElement>(`[data-environment="${EDITOR_ID}"]`)!;
  await click(row().querySelector<HTMLButtonElement>('[data-environment-action="edit"]')!);
  const form = () => row().querySelector<HTMLElement>("[data-environments-form]")!;
  const runs = page.provider.environmentRuns.length;
  await click(form().querySelector<HTMLButtonElement>('[data-environment-action="add-variable"]')!);
  const variable = () => form().querySelector<HTMLElement>('[data-environment-variable="0"]')!;
  await changeValue(variable().querySelector<HTMLInputElement>('[data-variable-field="name"]')!, "GITHUB_TOKEN");
  await changeValue(variable().querySelector<HTMLInputElement>('[data-variable-field="value"]')!, "ghp_x");
  const save = () => click(form().querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  const problem = () => form().querySelector<HTMLElement>("[data-environment-problem]");
  await save();
  expect(problem()?.getAttribute("data-environment-problem")).toBe("keyShaped");
  expect(problem()?.textContent).toContain("GITHUB_TOKEN looks like a key");
  expect(page.provider.environmentRuns.length).toBe(runs);
  page.unmount();
});

test("a pasted .env makes a key's name a secret, which saves once it names its host", async () => {
  const page = await open(withEditorRow(editorRow({ env: [] })));
  const row = () => card(page.container).querySelector<HTMLElement>(`[data-environment="${EDITOR_ID}"]`)!;
  await click(row().querySelector<HTMLButtonElement>('[data-environment-action="edit"]')!);
  const form = () => row().querySelector<HTMLElement>("[data-environments-form]")!;
  await click(form().querySelector<HTMLButtonElement>('[data-environment-action="add-variable"]')!);
  const name = form().querySelector<HTMLInputElement>('[data-environment-variable="0"] [data-variable-field="name"]')!;
  const paste = new window.Event("paste", { bubbles: true, cancelable: true });
  Object.defineProperty(paste, "clipboardData", {
    value: { getData: () => "NODE_ENV=production\nOPENAI_API_KEY=sk-pasted\n" },
  });
  await act(async () => {
    name.dispatchEvent(paste);
  });
  const kinds = () =>
    [...form().querySelectorAll<HTMLElement>("[data-environment-variable]")].map((v) =>
      v.getAttribute("data-variable-kind"),
    );
  expect(kinds()).toEqual(["value", "secret"]);
  const runs = page.provider.environmentRuns.length;
  await click(form().querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  expect(form().querySelector("[data-environment-problem]")?.getAttribute("data-environment-problem")).toBe(
    "secretHost",
  );
  expect(page.provider.environmentRuns.length).toBe(runs);
  await changeValue(
    form().querySelector<HTMLInputElement>('[data-environment-variable="1"] [data-variable-field="hosts"]')!,
    "api.openai.com",
  );
  await click(form().querySelector<HTMLButtonElement>('[data-environments="save"]')!);
  await settle();
  expect(page.provider.environmentRuns.at(-1)).toEqual({
    action: "save",
    id: EDITOR_ID,
    env: [{ name: "NODE_ENV", value: "production" }],
    secrets: [{ name: "OPENAI_API_KEY", value: "sk-pasted", hosts: ["api.openai.com"] }],
  });
  // The list names the secret and its host, never its value.
  expect(page.provider.environments.environments[0]!.env).toEqual([
    { name: "NODE_ENV", value: "production" },
    { name: "OPENAI_API_KEY", secret: "OPENAI_API_KEY", hosts: ["api.openai.com"] },
  ]);
  page.unmount();
});
