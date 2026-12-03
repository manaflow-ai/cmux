import { useSyncExternalStore } from "react";
import { useAutoRetry } from "../../agent-session/acpmux/autoRetry";
import { Sheet } from "../../ui/Sheet";
import { Tooltip } from "../../ui/Tooltip";
import { DialogButton, keyedIconProps } from "../../ui/DialogButton";
import { ChevronLeft, ChevronRight, Close } from "../../agent-session/acpmux/conversation/icons";
import type { Strings } from "../shared/i18n";
import { EnvironmentNetwork, EnvironmentScript, EnvironmentValues } from "./EnvironmentFields";
import type { EnvironmentSection } from "./environmentModel";
import type { EnvironmentState, EnvironmentStore } from "./environmentStore";
import { L } from "./strings";
import "./environment.css";

const errorKeys: Record<NonNullable<EnvironmentState["error"]>, string> = {
  load: L.envLoadFailed,
  save: L.envSaveFailed,
  // Never shown as an alert: a read that found no Default is read again on its own (below).
  missing: L.envStillLoading,
  name: L.envNameRequired,
  names: L.envInvalidNames,
  script: L.envScriptTooLarge,
  file: L.envFileFailed,
  copy: L.envCopyFailed,
  secret: L.envSecretRequired,
  hosts: L.envInvalidHosts,
  hostless: L.envSecretNoHosts,
  header: L.envInvalidHeader,
  route: L.envReservedHeader,
  value: L.envInvalidValue,
  retype: L.envSecretRetype,
  dropped: L.envRouteDropped,
  vaultDown: L.envVaultDown,
  vaultHost: L.envVaultPublicSuffix,
  vaultText: L.envVaultNotPlainText,
  vaultUnreadable: L.envVaultUnreadable,
  vaultRefused: L.envVaultRefused,
  click: L.envSaveNeedsClick,
};
const sections = {
  overview: L.envTitle,
  network: L.envNetwork,
  secrets: L.envSecrets,
  script: L.envScript,
  variables: L.envVariables,
};

export function EnvironmentSheet({ store, strings }: { store: EnvironmentStore; strings: Strings }) {
  const state = useSyncExternalStore(store.subscribe, store.getSnapshot);
  const { t } = strings;
  const { draft, original, section } = state;
  // A failed read of the environment, or one that found no Default, is a read: the sheet asks again
  // on its own, says nothing while it recovers and one quiet line once that lasts, with no button
  // (Leo, 2026-11-22: "vacuous decisions like that should be just done"). A failed `create` is not a
  // read (asking again makes an environment): it keeps its message and Retry.
  const unread = state.open && !draft && (state.error === "load" || state.error === "missing");
  const readAgain = unread && !store.retryCreates;
  const loadRetry = useAutoRetry(readAgain, () => void store.retry(), { busy: state.loading });
  // The suggested setup script is a read too: asked again on its own; writing one's own needs no wait.
  const deriveRetry = useAutoRetry(state.open && !!state.deriveFailed, () => void store.derive(), {
    busy: !!state.deriving,
  });
  // One row of the grouped list (design/design-language.md "Sheets and settings lists"): the title on the
  // left, the current value on the right (cut with an ellipsis, whole in its tooltip), a chevron.
  const row = (target: EnvironmentSection, detail: string) => (
    <Tooltip label={detail} anchor=".env-row-detail">
      <button type="button" className="env-drill env-row" onClick={() => store.section(target)}>
        <span className="env-row-title">{t(sections[target])}</span>
        <span className="env-row-detail">{detail}</span>
        <ChevronRight className="env-row-chevron" size={12} />
      </button>
    </Tooltip>
  );
  return (
    <Sheet
      open={state.open}
      onOpenChange={(open) => !open && store.close()}
      label={t(sections[section])}
      className="ui-glass ui-glass-floats cloud-environment-sheet"
      backdropClassName="cloud-environment-backdrop"
      side="top"
    >
      <form
        // Variable and secret values never go into a web swap's hand-off (swapHandoff.ts).
        data-cmux-sensitive=""
        onSubmit={(event) => {
          event.preventDefault();
          void store.save();
        }}
      >
        <header className="env-heading">
          {section !== "overview" && (
            <button
              type="button"
              className="env-icon"
              aria-label={t(L.envBack)}
              onClick={() => store.section("overview")}
            >
              <ChevronLeft size={14} />
            </button>
          )}
          <h2>{t(sections[section])}</h2>
          <button
            type="button"
            className="env-icon env-close"
            {...keyedIconProps(t(L.envClose), "escape")}
            disabled={state.saving}
            onClick={store.close}
          >
            <Close size={14} />
          </button>
        </header>
        {/* The one scroller: a fieldset clips and sizes oddly as a flex item, so it scrolls inside this. */}
        <div className="env-scroll">
          <fieldset className="env-body" disabled={state.saving}>
            {state.loading && !unread && <output>{t(L.loading)}</output>}
            {readAgain && loadRetry.stillTrying && <p className="env-note env-still-trying">{t(L.envStillLoading)}</p>}
            {draft && original && (
              <>
                {section === "overview" && (
                  <div className="env-fields">
                    <div className="env-group">
                      <div className="env-rows">
                        <label className="env-field env-row">
                          <span className="env-row-title">{t(L.envName)}</span>
                          <Tooltip label={draft.name} disabled={!original.is_default}>
                            <input
                              aria-label={t(L.envName)}
                              value={draft.name}
                              readOnly={original.is_default}
                              onChange={(event) => store.edit({ name: event.target.value })}
                            />
                          </Tooltip>
                        </label>
                      </div>
                      {original.is_default && <small className="env-help">{t(L.envDefaultLocked)}</small>}
                    </div>
                    {draft.network.mode === "limited" && <p className="env-note">{t(L.envNetworkPending)}</p>}
                    <div className="env-rows">
                      {row(
                        "network",
                        [
                          t(draft.network.mode === "full" ? L.envFull : L.envLimited),
                          ...(draft.network.mode === "limited" ? draft.network.domains.filter(Boolean) : []),
                          ...(draft.network.mode === "limited" && draft.network.package_managers
                            ? [t(L.envPackages)]
                            : []),
                        ].join(" · "),
                      )}
                      {row(
                        "secrets",
                        draft.secrets
                          .map((secret) => secret.name)
                          .filter(Boolean)
                          .join(", ") || t(L.envNone),
                      )}
                      {row(
                        "script",
                        t(
                          draft.script !== null && draft.script !== ""
                            ? L.envScriptCustom
                            : state.derivedScript
                              ? L.envScriptDerived
                              : L.envScriptUnset,
                        ),
                      )}
                      {row(
                        "variables",
                        draft.variables
                          .map((variable) => variable.name)
                          .filter(Boolean)
                          .join(", ") || t(L.envNone),
                      )}
                    </div>
                  </div>
                )}
                {section === "network" && <EnvironmentNetwork draft={draft} store={store} strings={strings} />}
                {(section === "secrets" || section === "variables") && (
                  <EnvironmentValues draft={draft} store={store} strings={strings} secrets={section === "secrets"} />
                )}
                {section === "script" && (
                  <EnvironmentScript
                    state={state}
                    store={store}
                    strings={strings}
                    deriveStillTrying={deriveRetry.stillTrying}
                  />
                )}
              </>
            )}
            {state.error && !readAgain && (
              <p role="alert" className="env-error">
                {t(errorKeys[state.error])}
              </p>
            )}
            {/* retry-prompt-ok: only a failed create gets here; asking again makes an environment. */}
            {!draft && !state.loading && store.retryCreates && (
              <button type="button" className="env-button" onClick={() => void store.retry()}>
                {t(L.retry)}
              </button>
            )}
          </fieldset>
        </div>
        <footer className="env-actions">
          <DialogButton
            dialogKey="escape"
            className="ui-button ui-btn env-button"
            data-variant="subtle"
            data-size="md"
            disabled={state.saving}
            onClick={store.close}
          >
            {t(L.cancel)}
          </DialogButton>
          <DialogButton
            dialogKey="return"
            className="ui-button ui-btn env-button env-primary"
            data-variant="solid"
            data-size="md"
            type="submit"
            disabled={!draft || state.saving}
          >
            {t(state.saving ? L.envSaving : L.envSave)}
          </DialogButton>
        </footer>
      </form>
    </Sheet>
  );
}
