// Settings > Extensions > Helper Apps: the helpers a person can open in a pane (any-content panes,
// Packages/Shared/CmuxRemoteLayerKit/PROTOCOL.md). The sample helper cmux carries comes first, so a
// fresh install has one to open, then each helper the person added. Each row has Open (a new tab of
// the focused pane); a helper found in the helpers folder (cmux-next/helpers) is listed too, and Open
// asks on cmux's card as for any path; Show Helpers Folder shows that folder in Finder. An added helper also has Remove (it only narrows what cmux trusts; the app stays
// on disk). The host runs each (`cmux.settings.helpers.run`, which forwards to `remoteLayer.open
// {helper}` or `remoteLayer.helpers.remove`); the page only forwards. Opened at this card by
// `#/settings/extensions?focus=card.helperApps`. The list is read with the section, after each
// action, and when a helper's badge changes (`cmux.settings.helpers.changed`); it does not poll. A
// helper with a badge on its tabs shows their counts added beside its name.
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { useLayoutEffect, useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import { useStore } from "../context";
import type { HelperAppsAction, HelperAppWire } from "../ops";
import { HELPER_APPS_KEY, helperAppsQuery } from "../sectionQueries";
import { t } from "../strings";
import { badgeLabel } from "./helperBadgeLabel";

export function HelperAppsCard({ reveal = false }: { reveal?: boolean }) {
  const store = useStore();
  const queryClient = useQueryClient();
  const query = useQuery(helperAppsQuery(store));
  const state = query.data ?? null;
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const card = useRef<HTMLElement>(null);
  const drawn = query.isFetched;
  useLayoutEffect(() => {
    if (drawn && reveal) card.current?.scrollIntoView?.({ block: "start" });
  }, [drawn, reveal]);
  const helpers = state?.available ? (state.helpers ?? []) : [];
  const run = (action: HelperAppsAction | "folder", helper?: HelperAppWire) => {
    setBusy(true);
    return store
      .runHelperApp(action === "folder" || !helper ? { action: "folder" } : { action, id: helper.id })
      .then((nextError) => {
        setError(nextError);
        return queryClient.invalidateQueries({ queryKey: HELPER_APPS_KEY });
      })
      .finally(() => setBusy(false));
  };
  const unavailable = drawn && (state === null || !state.available);
  return (
    <section className="group" data-card="helperApps" id="helper-apps" ref={card}>
      <h3 className="group-title">{t("settingsPage.helperApps.title")}</h3>
      <div className="rows">
        {unavailable ? (
          <div className="row" data-helper-apps-unavailable="">
            <span className="row-help">{t("settingsPage.helperApps.unavailable")}</span>
          </div>
        ) : drawn && helpers.length === 0 ? (
          <div className="row" data-helper-apps-empty="">
            <span className="row-help">{t("settingsPage.helperApps.empty")}</span>
          </div>
        ) : (
          helpers.map((helper) => {
            const name = helper.name.trim() || helper.path;
            return (
              <div className="row" data-helper-app={helper.id} key={helper.id}>
                <div className="row-main">
                  <div className="row-label">
                    <div className="row-title">
                      {name}
                      {(helper.badge ?? 0) > 0 && (
                        <span
                          className="helper-app-badge"
                          data-helper-app-badge=""
                          aria-label={t("settingsPage.helperApps.badge", String(helper.badge))}
                        >
                          {badgeLabel(helper.badge ?? 0)}
                        </span>
                      )}
                    </div>
                    <div className="row-help" data-helper-app-detail="">
                      {helper.bundled ? t("settingsPage.helperApps.bundled") : helper.path}
                    </div>
                  </div>
                  <span className="row-control">
                    <Button
                      variant="ghost"
                      className="button"
                      data-helper-app-action="open"
                      aria-label={t("settingsPage.helperApps.openNamed", name)}
                      disabled={busy}
                      onClick={() => void run("open", helper)}
                    >
                      {t("settingsPage.helperApps.open")}
                    </Button>
                    {!helper.bundled && !helper.inFolder && (
                      <Button
                        danger
                        variant="ghost"
                        className="button"
                        data-helper-app-action="remove"
                        aria-label={t("settingsPage.helperApps.removeNamed", name)}
                        disabled={busy}
                        onClick={() => void run("remove", helper)}
                      >
                        {t("settingsPage.remove")}
                      </Button>
                    )}
                  </span>
                </div>
              </div>
            );
          })
        )}
      </div>
      <div className="row" data-helper-apps-folder="">
        <span className="row-control">
          <Button
            variant="ghost"
            className="button"
            data-helper-apps-action="folder"
            disabled={busy || unavailable}
            onClick={() => void run("folder")}
          >
            {t("settingsPage.helperApps.showFolder")}
          </Button>
        </span>
      </div>
      {error && (
        <div className="row-error" role="alert" data-helper-apps-error="">
          {t("settingsPage.helperApps.failed", error)}
        </div>
      )}
    </section>
  );
}
