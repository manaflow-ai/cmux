// Settings > Mobile: the iPhone host the app runs (Packages/macOS/CmuxNext MobileHostSupervisor).
// The switch is the schema row mobile.allowIPhoneConnections above this card; the card is the
// host's live state (`iphone` in the host lists, through cmux.settings.host.changed), every text
// localized by the host. Room for more mobile parts goes here.
import { Button } from "../../../ui/Button";
import { useSettingsState, useStore } from "../context";
import { ActionRow } from "./ActionRow";
import { EmptyCallout } from "./EmptyCallout";
import { LOAD_FADE_CLASS, useLoadFade } from "../../../agent-session/shared/loadFade";

export function MobileCard() {
  const store = useStore();
  const { host } = useSettingsState();
  const state = host?.iphone;
  // The card arrives with the host's lists: after a blank first paint it fades in (shared/loadFade.ts).
  const fade = useLoadFade(Boolean(state));
  if (!state) return null;
  return (
    <section className={fade ? `group ${LOAD_FADE_CLASS}` : "group"} data-card="mobile" data-phase={state.phase}>
      <h3 className="group-title">{state.title}</h3>
      <div className="rows">
        <ActionRow title={state.status_title} help={state.status}>
          {state.sign_in ? (
            <Button
              type="button"
              variant="subtle"
              className="button"
              data-action="sign-in"
              onClick={() => void store.runAction("palette.auth.signIn")}
            >
              {state.sign_in}
            </Button>
          ) : state.phase === "removed" && state.allow_again_title ? (
            <Button type="button" className="button" data-allow-again="" onClick={() => void store.allowPhonesAgain()}>
              {state.allow_again_title}
            </Button>
          ) : null}
        </ActionRow>
        {state.account !== null && (
          <ActionRow title={state.account_title} help={state.account}>
            {null}
          </ActionRow>
        )}
        {state.space !== null && (
          <ActionRow title={state.space_title} help={state.space}>
            {null}
          </ActionRow>
        )}
        <ActionRow title={state.how_title} help={state.how}>
          {null}
        </ActionRow>
        {state.allowed && state.health && (
          <ActionRow
            title="Connection Health"
            help={`${state.health.connected_phones} phone${state.health.connected_phones === 1 ? "" : "s"} · ${state.health.active_sessions} active session${state.health.active_sessions === 1 ? "" : "s"}`}
          >
            <a
              href={`https://cmux.com${state.health.dashboard_path}`}
              target="_blank"
              rel="noreferrer"
              className="button"
              data-mobile-connectivity-dashboard=""
            >
              Open Dashboard
            </a>
          </ActionRow>
        )}
      </div>
      {state.allowed && (state.pending?.length ?? 0) > 0 && (
        <>
          <h3 className="group-title">{state.pending_title}</h3>
          <div className="rows" data-mobile-pending="">
            {state.pending?.map((request) => (
              <div className="row" key={request.id} data-pair-request={request.id}>
                <div className="row-main">
                  <div className="row-label">
                    <div className="row-title">{request.title}</div>
                    <div className="row-help">{request.subtitle}</div>
                  </div>
                  <div className="row-control action-row-control">
                    <Button
                      type="button"
                      className="button"
                      data-pair-deny={request.id}
                      onClick={() => void store.answerPair(request.id, false)}
                    >
                      {state.pair_deny_title}
                    </Button>
                    <Button
                      type="button"
                      className="button"
                      data-pair-allow={request.id}
                      onClick={() => void store.answerPair(request.id, true)}
                    >
                      {state.pair_allow_title}
                    </Button>
                  </div>
                </div>
              </div>
            ))}
          </div>
        </>
      )}
      {(state.allowed || state.phones.length > 0) && (
        <>
          <h3 className="group-title">{state.phones_title}</h3>
          <div className="rows" data-mobile-phones="">
            {state.phones.length === 0 ? (
              <div className="row row-callout">
                <EmptyCallout icon="phone" body={state.phones_empty} />
              </div>
            ) : (
              state.phones.map((phone) => (
                <div
                  className="row"
                  key={phone.id}
                  data-mobile-phone={phone.id}
                  data-connected={phone.connected ? "true" : "false"}
                  data-transport={phone.transport ?? undefined}
                  data-path={phone.path ?? undefined}
                >
                  <div className="row-main">
                    <div className="row-label">
                      <div className="row-title">{phone.title}</div>
                      <div className="row-help">{phone.subtitle}</div>
                    </div>
                    {phone.removable && (
                      <div className="row-control action-row-control">
                        <Button
                          type="button"
                          className="button"
                          aria-label={`${state.remove_title} ${phone.title}`}
                          data-remove-phone={phone.id}
                          onClick={() => void store.removePhone(phone.id)}
                        >
                          {state.remove_title}
                        </Button>
                      </div>
                    )}
                  </div>
                </div>
              ))
            )}
            {state.blocked && (
              <ActionRow title={state.blocked} help={state.blocked_help ?? ""}>
                {null}
              </ActionRow>
            )}
            {state.phones_error && (
              <div className="row">
                <output className="row-help block" data-mobile-error="">
                  {state.phones_error}
                </output>
              </div>
            )}
          </div>
        </>
      )}
    </section>
  );
}
