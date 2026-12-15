// The real pages, over their existing mock providers and the same cmuxPage bridge as the app.
import { HostError, installMockHost } from "../../../test/latency/mock-host";
import type { PageFixtureStep, PasswordsPageVariant, SettingsPageVariant } from "../format";
import type { SettingsClient } from "../../pages/settings/ops";
import { addPseudoLocales } from "../pseudo";
import type { StageContext } from "./context";
import { lookSettingsValues, schemeOf } from "../golden/look";

async function bridge(client: SettingsClient, ops: string[], streams: string[]) {
  const host = installMockHost(
    Object.fromEntries(ops.map((op) => [op, (params: unknown) => client.call(op, params)])),
    streams,
  );
  host.delayMs = 0;
  const stops = await Promise.all(
    streams.map((stream) => client.subscribe(stream, (event) => host.emit(stream, event))),
  );
  window.addEventListener("pagehide", () => stops.forEach((stop) => stop()), { once: true });
}

/** Wait on DOM changes, with a bounded failure instead of quietly capturing an unopened form. */
export function fixtureElement(selector: string): Promise<HTMLElement> {
  return new Promise((resolve, reject) => {
    const find = () => document.querySelector<HTMLElement>(selector);
    const found = find();
    if (found) return resolve(found);
    const observer = new MutationObserver(() => {
      const node = find();
      if (node) {
        observer.disconnect();
        clearTimeout(timer);
        resolve(node);
      }
    });
    const timer = setTimeout(() => {
      observer.disconnect();
      reject(new Error(`Gallery control missing: ${selector}`));
    }, 5000);
    observer.observe(document.body, { childList: true, subtree: true, attributes: true });
  });
}

export async function fixtureSteps(steps: PageFixtureStep[] = []): Promise<void> {
  for (const step of steps) {
    const node = await fixtureElement(step.selector);
    if (step.action === "click") node.click();
    else if (step.action === "focus") node.focus();
    else if (step.action === "select") {
      node.focus();
      (node as HTMLInputElement).select();
    } else if (step.action === "enter")
      node.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
    else if (step.action === "input" || step.action === "change") {
      const proto =
        node instanceof HTMLSelectElement
          ? HTMLSelectElement.prototype
          : node instanceof HTMLTextAreaElement
            ? HTMLTextAreaElement.prototype
            : HTMLInputElement.prototype;
      Object.getOwnPropertyDescriptor(proto, "value")!.set!.call(node, step.value ?? "");
      node.dispatchEvent(new Event(step.action, { bubbles: true }));
    }
    // React must commit one gesture before the next (input, then submit for example).
    await new Promise<void>((resolve) => requestAnimationFrame(() => resolve()));
  }
}

/** Controls that prove a settings fixture mounted. Empty cards have no row controls. */
export function settingsReadySelector(hasRows: boolean): string {
  return hasRows
    ? "[data-row-key] input:not(:disabled), [data-row-key] button:not(:disabled), [data-row-key] select:not(:disabled), [data-theme-picker]:not(:disabled), [data-card][data-empty]"
    : "[data-card]";
}

export async function mountSettingsPage(state: SettingsPageVariant, context: StageContext): Promise<void> {
  const { createMockClient } = await import("../../pages/settings/mockProvider");
  const { installCatalog } = await import("../../pages/settings/strings");
  const table = (await import("../../pages/settings/generated/strings.json")).default;
  addPseudoLocales(table);
  installCatalog(table);
  document.documentElement.lang = context.env.locale;
  const options = structuredClone(state.options ?? {});
  // Under a whole look (golden/look.ts), the values it puts in effect for this scheme, as the app lists them.
  const lookScheme = schemeOf(context.env.colorScheme);
  if (state.look) options.values = { ...lookSettingsValues(state.look, lookScheme), ...options.values };
  const themes = state.allThemes ? (await import("virtual:cmux-gallery/themes")).default : [];
  if (state.allThemes) {
    // The app publishes every bundled Ghostty theme and answers their colors.
    const { mockDomains } = await import("../../pages/settings/mockProvider");
    options.domains = { ...mockDomains, ...options.domains, themes: themes.map((theme) => theme.name) };
  }
  const mock = createMockClient(options);
  // Under a look, its named theme answers with the theme file's colors over it (the stage's theme).
  if (state.allThemes)
    mock.provider.themeColors = state.look
      ? themes.map((theme) => (theme.name === context.theme.name ? context.theme : theme))
      : themes;
  mock.provider.host = { ...mock.provider.host, ...structuredClone(state.host ?? {}) };
  // The stage's own window theme stands in for the user's Ghostty config, as the app sends the
  // colors in effect while appearance.theme is unset.
  if (mock.provider.host.theme) {
    const config = { ...context.theme, name: "" };
    // Under a look its theme file's theme is the app-wide one (the appearance.theme value): no space overrides it.
    const current = state.look ? { room: null, workspace: null, terminal: null } : undefined;
    mock.provider.host = {
      ...mock.provider.host,
      theme: { ...mock.provider.host.theme, config, ...(current && { current }) },
    };
  }
  if (state.accounts) mock.provider.accounts = structuredClone(state.accounts);
  if (state.environments) mock.provider.cloudEnvironments.environments = structuredClone(state.environments);
  if (state.worktreeProjects) mock.provider.worktreeProjects = structuredClone(state.worktreeProjects);
  if (state.legacyEnvironments) mock.provider.environments = structuredClone(state.legacyEnvironments);
  if (state.environmentsLate) mock.provider.environmentsLate = structuredClone(state.environmentsLate);
  if (state.sharedLinks) mock.provider.shares = structuredClone(state.sharedLinks);
  if (state.library) mock.provider.library = structuredClone(state.library);
  if (state.libraryRefusal) mock.provider.libraryRefusal = state.libraryRefusal;
  if (state.doctor) mock.provider.doctor = structuredClone(state.doctor);
  if (state.doctorTreatment)
    (await import("../../pages/settings/customizeDoctor")).setDoctorTreatment(state.doctorTreatment);
  if (state.keys) mock.provider.keys = structuredClone(state.keys);
  if (state.keys) mock.provider.keys = structuredClone(state.keys);
  if (state.hub) mock.provider.hub = structuredClone(state.hub);
  if (state.tokens) mock.provider.tokens = structuredClone(state.tokens);
  if (state.autocloud) mock.provider.autocloud = structuredClone(state.autocloud);
  if (state.connections) mock.provider.connections = structuredClone(state.connections);
  if (state.activeTeam && mock.provider.accounts.teams) {
    const teams = mock.provider.accounts.teams;
    mock.provider.accounts = {
      ...mock.provider.accounts,
      teams: { ...teams, options: teams.options.map((team) => ({ ...team, active: team.id === state.activeTeam })) },
    };
  }
  if (state.tailnet !== undefined) mock.provider.tailnet = structuredClone(state.tailnet);
  if (state.models !== undefined) mock.provider.models = structuredClone(state.models);
  if (state.modelsLoading) mock.provider.modelsReadHold = new Promise(() => {});
  if (state.modelAccessChecking) mock.provider.holdModelAccess = new Promise(() => {});
  if (state.agents) mock.provider.agents.state = { ...mock.provider.agents.state, ...structuredClone(state.agents) };
  if (state.endpoint)
    mock.provider.agents.endpoint = { ...mock.provider.agents.endpoint, ...structuredClone(state.endpoint) };
  if (state.harnesses) mock.provider.harnesses = structuredClone(state.harnesses);
  if (state.devices) mock.provider.devices = structuredClone(state.devices);
  if (state.channels !== undefined) mock.provider.channels = structuredClone(state.channels);
  if (state.channelSwitch !== undefined) mock.provider.channelSwitch = structuredClone(state.channelSwitch);
  if (state.switchRefusal !== undefined) mock.provider.switchRefusal = state.switchRefusal;
  if (state.signInHold) mock.provider.signInHold = new Promise<void>(() => {});
  if (state.integrations) mock.provider.integrations = structuredClone(state.integrations);
  window.addEventListener("pagehide", mock.close, { once: true });
  const client: SettingsClient = {
    call: (op, params) =>
      state.loading && (op === "cmux.settings.list" || op === "cmux.settings.snapshot")
        ? new Promise(() => {})
        : mock.client.call(op, params),
    subscribe: (stream, listener) => mock.client.subscribe(stream, listener),
  };
  // Every op and stream the mock serves, so a card whose calls the mock answers renders here too.
  await bridge(client, mock.provider.served.ops, mock.provider.served.streams);
  if (state.backdropImages) {
    const images = state.backdropImages;
    const replaceImages = () => {
      for (const img of document.querySelectorAll<HTMLImageElement>("img.backdrop-thumb, img.bg-shelf-img")) {
        const src = img.getAttribute("src") ?? "";
        const id = src.startsWith("museum/")
          ? decodeURIComponent(src)
          : // HostCards encodes a wallpaper id twice (the app decodes the path, then the segment).
            decodeURIComponent(decodeURIComponent(src.split("backdrop/")[1] ?? ""));
        if (images[id]) img.src = images[id]!;
      }
    };
    const observer = new MutationObserver(replaceImages);
    observer.observe(document.body, { childList: true, subtree: true });
    window.addEventListener("pagehide", () => observer.disconnect(), { once: true });
  }
  const { sectionHref } = await import("../../pages/settings/router");
  history.replaceState(
    null,
    "",
    `${location.pathname}${location.search}#${sectionHref(state.section, state.focus, state.workspace)}`,
  );
  document.documentElement.dataset.cmuxPage = "settings";
  await import("../../pages/settings/main");
  if (!state.loading && !state.options?.failing && state.options?.connected !== false) {
    const { categoryOf, categoryRows } = await import("../../pages/settings/categories");
    await fixtureElement(settingsReadySelector(categoryRows(categoryOf(state.section)).length > 0));
  }
  await fixtureSteps(state.steps);
}

export async function mountPasswordsPage(state: PasswordsPageVariant, context: StageContext): Promise<void> {
  const { MockPasswordsProvider } = await import("../../pages/passwords/mockProvider");
  const { PasswordOps } = await import("../../pages/passwords/types");
  const table = (await import("../../pages/passwords/generated/strings.json")).default;
  addPseudoLocales(table);
  document.documentElement.lang = context.env.locale;
  const provider = new MockPasswordsProvider(structuredClone(state.data));
  provider.authenticate = state.authenticate ?? true;
  provider.gesture = state.gesture ?? true;
  provider.confirm = state.confirm ?? true;
  const client: SettingsClient = {
    call: (op, params) => {
      if (state.loading && op === PasswordOps.state) return new Promise(() => {});
      if (state.failure?.op === op) throw new HostError(state.failure.code, state.failure.message);
      return provider.call(op, params);
    },
    subscribe: (stream, listener) => provider.subscribe(stream, listener),
  };
  await bridge(
    client,
    Object.values(PasswordOps).filter((op) => op !== PasswordOps.changed),
    [PasswordOps.changed, "cmux.page.connection", "cmux.page.command"],
  );
  document.documentElement.dataset.cmuxPage = "passwords";
  await import("../../pages/passwords/main");
  await fixtureSteps(state.steps);
}
