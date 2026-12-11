import type { AcpmuxSnapshot } from "./model";
import { currentModelCacheEpoch, readEpochCache, writeEpochCache } from "./modelCacheEpoch";

// What each harness's sessions last reported about themselves (model, permission modes, config
// options), kept per viewer. A harness switch draws the target harness's composer from it in the
// same frame as the pick, before acpmux has started that harness; the session's own summary
// replaces it once the session attaches. In the app the pane's web view has a non-persistent
// data store, so profiles last one app session; the first switch to a harness after a launch
// draws the catalog's first model until its session reports. Storage can be missing or blocked: then the profiles
// live for this page only.

type Summary = NonNullable<AcpmuxSnapshot["summary"]>;

export type HarnessProfile = {
  harness: string;
  /// The model a session acpmux just started on this harness reported, before any prompt.
  startModel?: string;
  /// The model the harness's last attached session ran.
  model?: string;
  modes?: Summary["modes"];
  /// Its last session reported its options and no permission modes (Pi): a new chat on it draws no
  /// Mode chip. Unset while unknown.
  modeless?: true;
  configOptions?: Summary["configOptions"];
  promptCapabilities?: Summary["promptCapabilities"];
};

const PROFILES_KEY = "cmux.acpmux.harnessProfiles.v1";

export class HarnessProfiles {
  private profiles: Map<string, HarnessProfile> | undefined;
  private saved = "";
  constructor(private readonly storage: () => Storage | undefined = defaultStorage) {}

  get(harness: string | undefined): HarnessProfile | undefined {
    return harness ? this.load().get(harness) : undefined;
  }

  /// Records what an attached session reports. `started` marks a session acpmux just started
  /// for a switch, whose model is the one a new chat on that harness starts on.
  observe(summary: AcpmuxSnapshot["summary"], started = false): void {
    if (!summary?.harness || !summary.sessionId) return;
    const profiles = this.load();
    const before = profiles.get(summary.harness);
    // A session that reported its config options answered `session/new`, whose answer carries its
    // modes too: none there (the published summary drops copied ones, permissionModes.ts) is none.
    const reportsOptions = (summary.configOptions?.length ?? 0) > 0;
    const modeless = summary.modes === undefined && (reportsOptions || before?.modeless === true);
    const next: HarnessProfile = {
      harness: summary.harness,
      startModel: started && summary.model ? summary.model : before?.startModel,
      model: summary.model ?? before?.model,
      modes: summary.modes ?? (reportsOptions ? undefined : before?.modes),
      ...(modeless ? { modeless: true as const } : {}),
      configOptions: summary.configOptions?.length ? summary.configOptions : before?.configOptions,
      promptCapabilities: summary.promptCapabilities ?? before?.promptCapabilities,
    };
    profiles.set(summary.harness, next);
    this.save();
  }

  private load(): Map<string, HarnessProfile> {
    if (this.profiles) return this.profiles;
    this.profiles = new Map();
    const value = readEpochCache<HarnessProfile[]>(this.storage(), PROFILES_KEY, currentModelCacheEpoch());
    if (Array.isArray(value)) {
      for (const entry of value) {
        if (typeof entry?.harness === "string") this.profiles.set(entry.harness, entry);
      }
    }
    return this.profiles;
  }

  private save(): void {
    const entries = [...this.load().values()];
    const text = JSON.stringify(entries);
    if (text === this.saved) return;
    this.saved = text;
    writeEpochCache(this.storage(), PROFILES_KEY, entries, currentModelCacheEpoch());
  }
}

function defaultStorage(): Storage | undefined {
  try {
    return globalThis.localStorage;
  } catch {
    return undefined;
  }
}

/// The pane's profiles, shared by the switch overlay and the client listener that feeds them.
export const harnessProfiles = new HarnessProfiles();
