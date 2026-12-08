// Settings > Chief (u2586): edits the person's Chief directly inline on the page (name, role,
// picture, personality, instructions, backend/model/effort, tools) with no extra list or "Edit
// Chief" header. Reads and writes through the host's page relay (`cmux.chief.profile.*`) and
// harness center (`cmux.chief.backend.*`), and filters Backend options to providers the person
// has set up (with a trailing "Connect other models..." option that opens Settings > Models).
import { useCallback, useEffect, useMemo, useState } from "react";
import { ChiefPage } from "../../home-channels/ChiefPage";
import { ChiefHost, HostChiefEditor } from "../../home-channels/chiefEditing";
import type { HomeChief } from "../../home-channels/types";
import { formatString, type Strings } from "../../shared/i18n";
import { useStore, useSettingsRouter, useSettingsState } from "../context";
import type { HarnessesState, ModelsState } from "../ops";
import { sectionHref } from "../router";
import { locale, t } from "../strings";
import { CHIEF_ENGINE, CHIEFS_ROWS } from "../cardRows";
import { GroupHeader } from "./GroupHeader";

export { CHIEF_ENGINE, CHIEFS_ROWS };

/** The Settings table as the editor's strings (the editor's keys come from the Home catalog). */
function settingsStrings(): Strings {
  return { language: locale(), t: (key) => t(key), format: (key, ...args) => formatString(t(key), args) };
}

const PROVIDER_TO_HARNESS: Record<string, string> = {
  anthropic: "claude",
  openai: "codex",
  google: "gemini",
  openrouter: "openrouter",
  xai: "grok",
};

/** Harness ids the person actually has set up (signed-in CLI accounts, enabled model connections, or healthy installs). */
function computeSetupHarnesses(models: ModelsState | null, harnesses: HarnessesState | null): Set<string> {
  const ready = new Set<string>();
  if (models?.claudeLogin?.signedIn) ready.add("claude");
  for (const conn of models?.personal.connections ?? []) {
    if (!conn.enabled || !conn.signedIn) continue;
    for (const family of conn.families ?? []) ready.add(family.toLowerCase());
    if (conn.launchHarness) ready.add(conn.launchHarness.toLowerCase());
    if (conn.kind === "endpoint" && conn.provider) ready.add(conn.provider.toLowerCase());
    const mapped = PROVIDER_TO_HARNESS[conn.provider?.toLowerCase() ?? ""];
    if (mapped) ready.add(mapped);
  }
  for (const account of harnesses?.accounts ?? []) {
    if (account.signedIn && account.family) ready.add(account.family.toLowerCase());
  }
  for (const row of harnesses?.harnesses ?? []) {
    if (row.kind === "terminal" || row.problem) continue;
    if (row.auth === "signedIn") {
      ready.add(row.id.toLowerCase());
    } else if (row.version && row.auth !== "signedOut" && row.auth !== "expired") {
      ready.add(row.id.toLowerCase());
    }
  }
  return ready;
}

const MEMORY = "chiefs";
type Seen = {
  chiefs: HomeChief[];
  canCreate: boolean;
  pictures: ReadonlyMap<string, string>;
  unavailable: boolean;
};

export function ChiefsCard(_props: { focus?: string | null }) {
  const store = useStore();
  const router = useSettingsRouter();
  const { models, harnesses } = useSettingsState();
  const host = useMemo(() => new ChiefHost(store.chiefCalls), [store]);
  const strings = useMemo(settingsStrings, []);
  const [account] = useState(() => store.cardAccount());
  const [seen] = useState(() => store.recallCard<Seen>(MEMORY));
  const [chiefs, setChiefs] = useState<HomeChief[] | undefined>(seen?.chiefs);
  const [canCreate, setCanCreate] = useState(seen?.canCreate ?? false);
  const [pictures, setPictures] = useState<ReadonlyMap<string, string>>(() => seen?.pictures ?? new Map());
  const [unavailable, setUnavailable] = useState(seen?.unavailable ?? false);
  useEffect(() => {
    if (chiefs) store.rememberCard(MEMORY, account, { chiefs, canCreate, pictures, unavailable } satisfies Seen);
  }, [store, account, chiefs, canCreate, pictures, unavailable]);
  const [error, setError] = useState<string | undefined>();
  const load = useCallback(async () => {
    try {
      const { chiefs: list, canCreate: allowed } = await host.listWithPolicy();
      setChiefs(list);
      setCanCreate(allowed);
      setUnavailable(false);
      const read = await Promise.all(
        list
          .filter((chief) => chief.avatar)
          .map(async (chief) => [chief.id, await host.picture(chief.id).catch(() => null)] as const),
      );
      setPictures(
        new Map(
          read.flatMap(([id, picture]) =>
            picture ? [[id, `data:${picture.mediaType};base64,${picture.data}`] as const] : [],
          ),
        ),
      );
    } catch {
      setChiefs([]);
      setCanCreate(false);
      setUnavailable(true);
    }
  }, [host]);
  useEffect(() => {
    void load();
  }, [load]);
  const editor = useMemo(
    () =>
      new HostChiefEditor(
        host,
        (saved) => {
          if (saved) void load();
        },
        setError,
      ),
    [host, load],
  );
  const setupHarnesses = useMemo(() => computeSetupHarnesses(models, harnesses), [models, harnesses]);
  const primary = chiefs?.find((chief) => chief.isDefault) ?? chiefs?.[0];
  if (primary) {
    return (
      <section className="group chiefs-card editing" data-card="chiefs">
        <GroupHeader title="Profile" />
        <ChiefPage
          key={primary.id}
          service={editor}
          strings={strings}
          chief={primary}
          picture={pictures.get(primary.id)}
          allowChiefsTool={canCreate}
          embedded
          setupHarnesses={setupHarnesses}
          onConnectModels={() => router.history.push(sectionHref("models"))}
        />
        {error && (
          <p className="row-error" role="alert">
            {error}
          </p>
        )}
      </section>
    );
  }
  if (chiefs === undefined) return null;
  return (
    <section className="group chiefs-card" data-card="chiefs">
      <div className="rows models-rows models-connections chiefs-rows">
        <div className="row">
          <p className="row-help m-0">{t(unavailable ? "chief.settings.unavailable" : "chief.settings.empty")}</p>
        </div>
      </div>
    </section>
  );
}
