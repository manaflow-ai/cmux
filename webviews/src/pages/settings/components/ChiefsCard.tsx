// Settings > Chief (u2586): edits the person's Chief directly inline on the page (name, role,
// picture, personality, instructions, backend/model/effort, tools) with no extra list or "Edit
// Chief" header. Reads and writes through the host's page relay (`cmux.chief.profile.*`) and
// harness center (`cmux.chief.backend.*`). Its Backend menu lists every harness the model picker
// does (with a trailing "Connect other models..." option that opens Settings > Models).
import { useCallback, useEffect, useMemo, useState } from "react";
import { ChiefPage } from "../../home-channels/ChiefPage";
import { ChiefHost, HostChiefEditor } from "../../home-channels/chiefEditing";
import type { HomeChief } from "../../home-channels/types";
import { formatString, type Strings } from "../../shared/i18n";
import { useStore, useSettingsRouter } from "../context";
import { sectionHref } from "../router";
import { locale, t } from "../strings";
import { CHIEF_ENGINE, CHIEFS_ROWS } from "../cardRows";
import { GroupHeader } from "./GroupHeader";
import { SettingsErrorRow } from "./SettingsErrorRow";

export { CHIEF_ENGINE, CHIEFS_ROWS };

/** The Settings table as the editor's strings (the editor's keys come from the Home catalog). */
function settingsStrings(): Strings {
  return { language: locale(), t: (key) => t(key), format: (key, ...args) => formatString(t(key), args) };
}

async function loadChiefPictures(host: ChiefHost, list: readonly HomeChief[]): Promise<ReadonlyMap<string, string>> {
  const avatarRequests: Promise<readonly [string, Awaited<ReturnType<typeof host.picture>> | null]>[] = [];
  for (let i = 0; i < list.length; i += 1) {
    const chief = list[i]!;
    if (chief.avatar) {
      avatarRequests.push(
        host.picture(chief.id).then(
          (picture) => [chief.id, picture] as const,
          () => [chief.id, null] as const,
        ),
      );
    }
  }
  const read = await Promise.all(avatarRequests);
  const nextPictures = new Map<string, string>();
  for (let i = 0; i < read.length; i += 1) {
    const [id, picture] = read[i]!;
    if (picture) nextPictures.set(id, `data:${picture.mediaType};base64,${picture.data}`);
  }
  return nextPictures;
}

export function ChiefsCard(_props: { focus?: string | null }) {
  const store = useStore();
  const router = useSettingsRouter();
  const host = useMemo(() => new ChiefHost(store.chiefCalls), [store]);
  const strings = useMemo(() => settingsStrings(), []);
  const [chiefs, setChiefs] = useState<HomeChief[] | undefined>();
  const [canCreate, setCanCreate] = useState(false);
  const [pictures, setPictures] = useState<ReadonlyMap<string, string>>(new Map());
  const [unavailable, setUnavailable] = useState(false);
  const [error, setError] = useState<string | undefined>();
  const load = useCallback(async () => {
    try {
      const { chiefs: list, canCreate: allowed } = await host.listWithPolicy();
      setChiefs(list);
      setCanCreate(allowed);
      setUnavailable(false);
      setPictures(await loadChiefPictures(host, list));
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
        {unavailable ? (
          <SettingsErrorRow message={t("chief.settings.unavailable")} retry={() => void load()} />
        ) : (
          <div className="row">
            <p className="row-help m-0">{t("chief.settings.empty")}</p>
          </div>
        )}
      </div>
    </section>
  );
}
