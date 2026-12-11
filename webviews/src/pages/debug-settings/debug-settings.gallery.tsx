// l10n-allow-file: gallery fixtures (sample tunables), not shipped UI.
// Debug Settings (cmux-page://cmux.debug-settings/): the same page main.tsx mounts, over the
// in-memory provider with sample tunables of every control kind (including the omnibar glass
// knobs), so new kinds and states show without the app.
import { useState } from "react";
import { componentEntry } from "../../gallery/format";
import { UiProvider } from "../../ui/UiProvider";
import { createStrings } from "../shared/i18n";
import { DebugSettingsPage } from "./DebugSettingsPage";
import table from "./generated/strings.json";
import { MockDevKnobs } from "./mockDevKnobs";
import { MockDebugTunablesProvider } from "./mockProvider";
import { DebugSettingsStore } from "./store";
import { DEV_KNOBS_SELECTION, type DevKnobProblem, type DevKnobValue, type TunableValue } from "./types";

/** A DEV build's dev knobs: a preset, hand edits over it, problems and failed processes. */
type DevKnobsProps = {
  preset?: string;
  values?: Record<string, DevKnobValue>;
  problems?: DevKnobProblem[];
  notes?: string[];
  profile?: string;
  processErrors?: Record<string, string>;
};

type Props = {
  overrides?: Record<string, TunableValue>;
  selection?: string;
  query?: string;
  offline?: boolean;
  noHangs?: boolean;
  /** Absent: a NIGHTLY page with no dev knobs. */
  devKnobs?: DevKnobsProps;
  view?: "page" | "hud";
};

function DebugSettingsGallery({
  overrides = {},
  selection = "all",
  query = "",
  offline = false,
  noHangs = false,
  devKnobs,
  view,
}: Props) {
  const [store] = useState(() => {
    const provider = new MockDebugTunablesProvider(undefined, undefined, overrides);
    provider.selection = selection;
    provider.query = query;
    provider.offline = offline;
    if (noHangs) provider.hangs = { ...provider.hangs, items: [] };
    if (devKnobs) {
      const knobs = new MockDevKnobs(undefined, devKnobs.preset);
      for (const [key, value] of Object.entries(devKnobs.values ?? {})) knobs.set(key, value);
      knobs.problems = devKnobs.problems ?? [];
      knobs.notes = devKnobs.notes ?? [];
      knobs.profile = devKnobs.profile ?? "default";
      knobs.processErrors = devKnobs.processErrors ?? {};
      provider.devKnobs = knobs;
      provider.view = view;
    }
    return new DebugSettingsStore(provider, { writeClipboard: async () => {} });
  });
  const [strings] = useState(() => createStrings(table));
  const [root, setRoot] = useState<HTMLDivElement | null>(null);
  return (
    // The HUD is a small panel in the app: its stage is that panel's width.
    <div ref={setRoot} style={view === "hud" ? { height: "100%", maxWidth: 280 } : { height: "100%" }}>
      {root ? (
        <UiProvider container={root}>
          <DebugSettingsPage store={store} strings={strings} />
        </UiProvider>
      ) : null}
    </div>
  );
}

export default componentEntry<Props>({
  id: "pages.debug-settings",
  title: "Debug Settings",
  area: "Pages",
  height: 640,
  widths: { narrow: 360, normal: 1000, wide: 1400 },
  covers: [
    "page:cmux.debug-settings",
    "pages/debug-settings/DebugSettingsPage.tsx#DebugSettingsPage",
    "pages/debug-settings/TunableControl.tsx#TunableControlView",
    "pages/debug-settings/DebugSettingsPage.tsx#HangsCard",
    "pages/debug-settings/DevKnobs.tsx#DevKnobsPanel",
    "pages/debug-settings/DevKnobs.tsx#DevKnobsHud",
    "pages/debug-settings/DevKnobs.tsx#PresetBar",
  ],
  load: async () => DebugSettingsGallery,
  styles: async () => {
    await import("../shared/pageBase.css");
    await import("./styles.css");
  },
  variants: {
    normal: { note: "Every tunable, one row per control kind, nothing changed.", props: {} },
    changed: {
      note: "Two omnibar glass knobs and a spring differ from their defaults; the Changed list is shown.",
      props: {
        selection: "changed",
        overrides: {
          "browser.omnibar.glass.tint": 0.4,
          "browser.omnibar.glass.shadow": false,
          "motion.spring.move": { response: 0.5, dampingFraction: 0.7 },
        },
      },
    },
    section: {
      note: "The Browser section with the omnibar glass design and its live knobs.",
      props: { selection: "browser" },
    },
    search: { note: "A search across every section.", props: { query: "omnibar" } },
    hangs: {
      note: "Debug Settings > Hangs: the hang-file toggle and the recent hangs, one the app came back from and one it was killed in.",
      props: { selection: "hangs" },
    },
    "hangs-empty": {
      note: "Hangs with no hang file recorded yet.",
      props: { selection: "hangs", noHangs: true },
    },
    "nothing-changed": {
      note: "The Changed list when every tunable has its default.",
      props: { selection: "changed" },
    },
    disconnected: { note: "The app does not answer.", props: { offline: true } },
    "dev-knobs-off": {
      note: "DEV build > Dev Knobs: every knob at its default, the Off preset current, the preset bar above.",
      props: { selection: DEV_KNOBS_SELECTION, devKnobs: { preset: "off" } },
    },
    "dev-knobs-high-load": {
      note: "High Load applied: load and fake agents running with their pids, slow disk, frame-time overlay.",
      props: { selection: DEV_KNOBS_SELECTION, devKnobs: { preset: "high-load" } },
    },
    "dev-knobs-offline": {
      note: "Offline applied.",
      props: { selection: DEV_KNOBS_SELECTION, devKnobs: { preset: "offline" } },
    },
    "dev-knobs-flaky-network": {
      note: "Flaky Network applied: latency, jitter, loss and a late, failing daemon.",
      props: { selection: DEV_KNOBS_SELECTION, devKnobs: { preset: "flaky-network" } },
    },
    "dev-knobs-custom-problem": {
      note: "Hand edits that match no preset (Custom), a flag override, a fresh profile, a bad value in the file, a failed load process and a plan note.",
      props: {
        selection: DEV_KNOBS_SELECTION,
        devKnobs: {
          preset: "high-load",
          values: { "net.offline": true, "flags.overrides": { "experiments.forum": true, "chief.web": false } },
          profile: "fresh-1765400000",
          problems: [
            { key: "daemon.delayMs", message: "daemon.delayMs takes 0 to 10000, not 99999" },
            { key: "net.speed", message: "no knob named net.speed" },
          ],
          processErrors: { load: "cmux dev load exited with status 1" },
          notes: ["no app socket: fake agents are off"],
        },
      },
    },
    "dev-knobs-tunables": {
      note: "A DEV build on another selection: the preset bar stays one click away above the tunables.",
      props: { selection: "browser", devKnobs: { preset: "slow-daemon" } },
    },
    "hud-off": {
      note: "The floating dev knobs HUD (view: hud) with nothing on.",
      height: 420,
      props: { view: "hud", devKnobs: { preset: "off" } },
    },
    "hud-high-load": {
      note: "The floating dev knobs HUD (view: hud) with High Load current and both helper processes running.",
      height: 420,
      props: { view: "hud", devKnobs: { preset: "high-load" } },
    },
    "hud-offline": {
      note: "The floating dev knobs HUD (view: hud) with Offline current and the Offline switch on.",
      height: 420,
      props: { view: "hud", devKnobs: { preset: "offline" } },
    },
    "hud-flaky-network": {
      note: "The floating dev knobs HUD (view: hud) with Flaky Network current.",
      height: 420,
      props: { view: "hud", devKnobs: { preset: "flaky-network" } },
    },
    "hud-slow-daemon": {
      note: "The floating dev knobs HUD (view: hud) with Slow Daemon current.",
      height: 420,
      props: { view: "hud", devKnobs: { preset: "slow-daemon" } },
    },
    "hud-custom": {
      note: "The HUD with hand edits (Custom) and a problem.",
      height: 420,
      props: {
        view: "hud",
        devKnobs: {
          preset: "offline",
          values: { "daemon.stall": true },
          problems: [{ key: "net.speed", message: "no knob named net.speed" }],
        },
      },
    },
    narrow: {
      note: "The Browser section; at the narrow width (cx-bbe2) labels sit above their controls and the sections form a strip above the list.",
      props: { selection: "browser" },
    },
    "toggle-live": {
      note: "A switch click applies at once: the row shows as changed and Reset All turns on.",
      props: { selection: "browser" },
      play: async (ctx) => {
        await ctx.waitFor(() => ctx.document.querySelector('[data-testid="ds.control.browser.omnibar.glass.shadow"]'));
        // At the narrow width the row is below the fold; a person scrolls to it first.
        ctx.document
          .querySelector('[data-testid="ds.control.browser.omnibar.glass.shadow"]')
          ?.scrollIntoView({ block: "center" });
        await ctx.click({ selector: '[data-testid="ds.control.browser.omnibar.glass.shadow"]' });
        await ctx.waitFor(() =>
          ctx.document.querySelector('[data-testid="ds.row.browser.omnibar.glass.shadow"][data-changed="true"]'),
        );
        await ctx.waitFor(
          () => !ctx.document.querySelector<HTMLButtonElement>('[data-testid="ds.resetAll"]')?.disabled,
        );
      },
    },
  },
});
