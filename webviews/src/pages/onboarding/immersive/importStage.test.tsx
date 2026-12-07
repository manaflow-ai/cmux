import { afterAll, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { installDom } from "../../settings/testDom";
import { createStrings } from "../../shared/i18n";
import type { PageClient } from "../../shared/pageClient";
import { importState } from "../fixtures";
import table from "../generated/strings.json";
import { ImmersiveOnboardingRoot, type ImmersivePayload } from "./ImmersiveOnboarding";

afterAll(installDom());

test("first run keeps Chrome profile names through selection and a partial import", async () => {
  const calls: unknown[] = [];
  let publish: ((state: ImmersivePayload) => void) | undefined;
  const client: PageClient = {
    call: async (_op, params) => {
      calls.push(params);
      return {} as never;
    },
    subscribe: async <E,>(_stream: string, receive: (event: E, seq: number) => void) => {
      publish = (state) => receive(state as unknown as E, 1);
      return () => {
        publish = undefined;
      };
    },
    handle: () => () => {},
  };
  const importer = importState("chromeProfiles").importer!;
  const initial: ImmersivePayload = {
    immersive: true,
    surface: "overlay",
    stage: "Import",
    stageIndex: 4,
    isExpandingFromSplash: false,
    beat: 0,
    tourCounter: "",
    tourTitle: "",
    tourSubtitle: "",
    tourInteractiveComplete: false,
    tourAutoAdvance: false,
    isCurrentBeatGated: false,
    nudgeToken: 0,
    isMuted: true,
    showDevBar: false,
    safeInsets: { top: 0, bottom: 0, left: 0, right: 0 },
    showcaseRect: { x: 0, y: 0, width: 0, height: 0 },
    memberName: "Test",
    detectedAgentCount: 0,
    agentsLoaded: true,
    agents: [],
    launchAtLogin: false,
    accessibilityGranted: false,
    screenRecordingGranted: false,
    allPermissionsGranted: false,
    importer,
    importerCanStart: true,
    workStyle: "gui",
    density: "",
    densities: [],
    backgrounds: [],
    cues: [],
  };
  const container = document.createElement("div");
  document.body.append(container);
  const strings = createStrings(table, ["en"]);
  const root = createRoot(container);
  await act(async () => root.render(<ImmersiveOnboardingRoot client={client} initial={initial} strings={strings} />));
  try {
    expect(container.textContent).toContain("Google Chrome (4 profiles)");
    const checkbox = container.querySelector<HTMLButtonElement>('[aria-label="Google Chrome · Work (Profile 2)"]');
    expect(checkbox?.getAttribute("aria-checked")).toBe("true");
    await act(async () => checkbox?.click());
    expect(calls).toContainEqual({ action: "importToggleProfile", id: "chrome/2" });

    const completed = importState("signInsFailed").importer!;
    const counts = completed.summary!.counts;
    await act(async () => {
      publish?.({
        ...initial,
        importerCanStart: false,
        importer: {
          ...completed,
          rows: importer.rows.map((row) =>
            row.kind === "profile" ? { ...row, state: { kind: "done", counts } } : row,
          ),
        },
      });
    });
    expect(container.querySelector(".imm-import-summary")?.textContent).toContain(
      strings.t("onboarding.import.cookiesNotRead"),
    );
    expect(container.querySelector(".imm-import-summary")?.getAttribute("data-warning")).toBe("true");
    expect(container.querySelectorAll(".imm-row-title")[2]?.textContent).toBe("Google Chrome · Work (Profile 2)");
  } finally {
    await act(async () => root.unmount());
    container.remove();
  }
});
