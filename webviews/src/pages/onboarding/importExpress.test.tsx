// Shared modern BrowserImportView in the standalone Command Palette "Import from browser" window:
// fanned browser icons, direct interactive profile rows, kind pill toggles, Keep history in sync
// switch, and inline grant/importing states — all firing gestures synchronously on user click.
import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { installDom } from "../settings/testDom";
import { createStrings } from "../shared/i18n";
import { importState, type ImportFixture } from "./fixtures";
import table from "./generated/strings.json";
import { OnboardingPage } from "./Onboarding";
import { BrowserImportView } from "./BrowserImportView";
import { IMPORT_KIND_LABELS, formatImmersiveCounts } from "./browserImportModel";
import { OPS } from "./ops";
import { OnboardingStore } from "./store";

const restore = installDom();
afterAll(restore);

const strings = createStrings(table, ["en"]);

/** A client that records each call (op and params) and answers nothing. */
function recording() {
  const calls: { op: string; params: unknown }[] = [];
  const client = {
    call: async (op: string, params: unknown) => {
      calls.push({ op, params });
      return {} as never;
    },
    subscribe: async () => () => {},
    handle: () => () => {},
  };
  return { calls, client };
}

async function mount(fixture: ImportFixture = "ready") {
  const { calls, client } = recording();
  const state = importState(fixture);
  const store = new OnboardingStore(client, state);
  const root = document.createElement("div");
  document.body.append(root);
  await act(async () => createRoot(root).render(<OnboardingPage store={store} strings={strings} />));
  calls.length = 0;
  return { calls, root };
}

const button = (root: HTMLElement, text: string) =>
  [...root.querySelectorAll<HTMLButtonElement>("button")].find((candidate) => candidate.textContent?.trim() === text);

test("ready renders the fanned browser icons, checked-browser subtitle, and interactive rows directly", async () => {
  const { root } = await mount();
  expect(root.querySelector(".bi-root")?.getAttribute("data-variant")).toBe("standalone");
  expect(root.querySelectorAll(".bi-stack-icon").length).toBeGreaterThan(0);
  const sub = root.querySelector<HTMLElement>(".bi-sub");
  expect(sub).not.toBeNull();
  // Northwind is the fixture's one checked browser; Meridian (Full Disk Access) is not checked.
  expect(sub!.textContent).toContain("Northwind");
  expect(sub!.textContent).not.toContain("Meridian");
  expect(root.querySelectorAll(".bi-row[data-row]").length).toBeGreaterThan(0);
});

test("Chrome profiles share a browser count and have individually named choices", async () => {
  const { root } = await mount("chromeProfiles");
  expect(root.querySelector(".bi-sub")?.textContent).toContain("Google Chrome (4 profiles)");
  const labels = [...root.querySelectorAll(".bi-profile-row input[type=checkbox]")].map(
    (input) => input.getAttribute("aria-label") ?? "",
  );
  expect(labels).toEqual([
    "Google Chrome · Personal",
    "Google Chrome · Work (Profile 1)",
    "Google Chrome · Work (Profile 2)",
    "Google Chrome · School",
  ]);
  expect([...root.querySelectorAll(".bi-profile-row .bi-row-title")].map((title) => title.textContent ?? "")).toEqual(
    labels,
  );
});

test("a partial import tells you what came over and which data couldn't be read", async () => {
  const { root } = await mount("signInsFailed");
  const result = root.querySelector(".bi-summary");
  expect(result?.textContent).toContain("42");
  expect(result?.textContent).toContain(strings.t("onboarding.import.cookiesNotRead"));
  expect(result?.getAttribute("data-warn")).toBe("true");
});

test("a zero-item import reports that no data came over and has no success mark", async () => {
  const { root } = await mount("emptyImport");
  expect(root.querySelector(".bi-summary")?.textContent).toBe(strings.t("onboarding.import.noDataImported"));
  expect(root.querySelector(".bi-status-ok")).toBeNull();
  expect(root.querySelector('.bi-row[data-state="done"] .bi-row-detail')?.textContent).toBe(
    strings.t("onboarding.import.noDataImported"),
  );
});

test("kind pills and Keep history in sync switch fire direct user-gesture ops once each", async () => {
  const { calls, root } = await mount();
  const bookmarks = root.querySelector<HTMLInputElement>('.bi-kind-pill[data-kind="bookmarks"] input[type="checkbox"]');
  const syncSwitch = root.querySelector<HTMLButtonElement>('.bi-switch[role="switch"]');
  expect(bookmarks).not.toBeNull();
  expect(syncSwitch).not.toBeNull();
  await act(async () => bookmarks!.click());
  await act(async () => syncSwitch!.click());
  expect(calls).toEqual([
    { op: OPS.toggleKind, params: { kind: "bookmarks" } },
    { op: OPS.toggleKeepInSync, params: {} },
  ]);
});

test("the Full Disk Access and folder access buttons sit in their rows and act once each", async () => {
  const { calls, root } = await mount();
  const fda = button(root, strings.t("onboarding.button.openSystemSettings"));
  const folder = button(root, strings.t("onboarding.access.allow"));
  expect(fda).toBeDefined();
  expect(folder).toBeDefined();
  await act(async () => fda!.click());
  await act(async () => folder!.click());
  expect(calls).toEqual([
    { op: OPS.openFullDiskAccess, params: {} },
    { op: OPS.askAccess, params: { browser: "orbit" } },
  ]);
});

test("importing names the profile being read and shows per-row progress", async () => {
  const { root } = await mount("importing");
  const sub = root.querySelector<HTMLElement>(".bi-sub");
  expect(sub).not.toBeNull();
  expect(sub!.textContent).toContain("Northwind");
  expect(root.querySelector('.bi-row[data-state="importing"]')).not.toBeNull();
  expect(root.querySelector('.bi-row[data-state="done"] .bi-status-ok')).not.toBeNull();
});

test("shared BrowserImportView renders in immersive mode and fires handlers synchronously", async () => {
  const events: string[] = [];
  const state = importState("ready");
  const root = document.createElement("div");
  document.body.append(root);
  await act(async () =>
    createRoot(root).render(
      <BrowserImportView
        importer={state.importer}
        variant="immersive"
        actions={
          <button type="button" data-immersive-cta="">
            Import Selected
          </button>
        }
        labels={{
          title: "Import Browser Data",
          subtitle: "Bring your browsing into cmux.",
          notSearched: "Checking…",
          checking: "Checking…",
          emptyTitle: "None",
          emptyDetail: "",
          folderAccessNeeded: "Folder access needed",
          allowAccess: "Allow Access…",
          needsFullDiskAccess: "Needs Full Disk Access",
          openSystemSettings: "Open Settings",
          defaultProfile: "Default profile",
          done: "Done",
          importing: "Importing…",
          waiting: "Waiting…",
          failed: "Failed",
          keepInSyncTitle: "Keep history in sync",
          keepInSyncDetail: "Mirror new history.",
          accessTitle: (b) => `Allow ${b}`,
          accessHow: (b) => `Grant ${b}`,
          accessNotGranted: () => "Not granted",
          consentTitle: "Unlock",
          consentLine: () => "Keychain",
          consentDenied: "Denied",
          skipPasswords: "Skip passwords",
          passwordsCSV: "CSV",
          kindLabel: (k) => IMPORT_KIND_LABELS[k] ?? k,
          rowDetail: (r) => ({ text: r.profileName || "Default", tooltip: null }),
          summaryLine: () => formatImmersiveCounts(state.importer?.summary?.counts),
          importFromBrowserAria: (b) => `Import from ${b}`,
          dataGroupAria: "Data to import",
        }}
        handlers={{
          onToggleProfile: (id) => events.push(`profile:${id}`),
          onToggleKind: (kind) => events.push(`kind:${kind}`),
          onToggleKeepInSync: () => events.push("sync"),
          onAskAccess: (browser) => events.push(`access:${browser}`),
          onOpenFullDiskAccess: () => events.push("fda"),
          onSkipPasswords: () => events.push("skipPasswords"),
          onPasswordsCSV: () => events.push("csv"),
        }}
      />,
    ),
  );
  expect(root.querySelector(".bi-root")?.getAttribute("data-variant")).toBe("immersive");
  expect(root.querySelector("[data-immersive-cta]")).not.toBeNull();
  await act(async () => root.querySelector<HTMLElement>('[data-row="northwind/Default"] .bi-row-title')!.click());
  await act(async () => root.querySelector<HTMLInputElement>('.bi-kind-pill[data-kind="history"] input')!.click());
  await act(async () => root.querySelector<HTMLButtonElement>('.bi-switch[role="switch"]')!.click());
  expect(events).toEqual(["profile:northwind/Default", "kind:history", "sync"]);
});
