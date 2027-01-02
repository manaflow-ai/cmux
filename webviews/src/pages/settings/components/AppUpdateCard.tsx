// Updates > App Update: what the app update does now, from the host lists' `app_update` (the app's
// UpdaterService, live through cmux.settings.host.changed). A download runs with no sidebar card
// (Leo 2026-11-03, after ChatGPT's one-step update), so its progress and Cancel live here, and so
// does a failed check's or download's Try Again, background ones included. Under them, Go Back to
// Previous Build names the build this Mac kept (PreviousBuildRow), and Switch to cmux Classic puts Classic back
// where NEXT replaced it (ClassicSwitchRow). Every text is the host's.
// retry-prompt-ok: the host (UpdaterService) owns these actions; a download's Try Again installs an update.
import { useEffect, useState } from "react";
import { Button } from "../../../ui/Button";
import { deepEqual, useRowState, useSettingsSelector, useStore } from "../context";
import type { AppUpdateAction, AppUpdateState, ClassicSwitch, PreviousBuild } from "../ops";
import { ActionRow } from "./ActionRow";
import { ChangelogButton } from "./Phase1Rows";
import { ClassicSwitchRow } from "./ClassicSwitchRow";
import { PreviousBuildRow } from "./PreviousBuildRow";
import { LOAD_FADE_CLASS, useLoadFade } from "../../../agent-session/shared/loadFade";
import { useColorScheme } from "../colorScheme";
import iconDebug from "../assets/app-icon-debug.png";
import iconNightly from "../assets/app-icon-nightly.png";
import iconRC from "../assets/app-icon-rc.png";
import iconStableDark from "../assets/app-icon-stable-dark.png";
import iconStableLight from "../assets/app-icon-stable.png";

type AppIconChannel = "nightly" | "rc" | "dev" | "stable";

function detectChannel(
  status: string,
  channelSetting: unknown,
  devBuild: boolean | undefined,
  track: AppUpdateState["track"],
): AppIconChannel {
  // Prefer the host's authoritative build track so a fixed stable build never reads as Nightly
  // from the shared `updates.channel` default.
  if (track === "stable") return "stable";
  if (track === "rc") return "rc";
  if (track === "nightly" || track === "nightly-next") return "nightly";
  if (track === "development") return "dev";
  const s = status.toLowerCase();
  const c = typeof channelSetting === "string" ? channelSetting.toLowerCase() : "";
  if (devBuild || /\bdev\b/.test(s)) return "dev";
  if (/\brc\b/.test(s) || s.includes("release candidate")) return "rc";
  if (s.includes("nightly")) return "nightly";
  if (c === "nightly" || c === "canary") return "nightly";
  if (c === "rc") return "rc";
  if (c === "dev") return "dev";
  return "stable";
}

function appIconFor(channel: AppIconChannel, colorScheme: "light" | "dark"): string {
  if (channel === "nightly") return iconNightly;
  if (channel === "rc") return iconRC;
  if (channel === "dev") return iconDebug;
  return colorScheme === "dark" ? iconStableDark : iconStableLight;
}

function parseHeroHeading(
  status: string,
  channel: AppIconChannel,
): { title: string; version: string | null; upToDate: boolean } {
  const match = /^You have\s+(.+)$/i.exec(status.trim());
  if (!match) return { title: status, version: null, upToDate: false };
  const version = match[1]!.replace(/\.$/, "");
  const title =
    channel === "nightly" ? "cmux Nightly" : channel === "rc" ? "cmux RC" : channel === "dev" ? "cmux Dev" : "cmux";
  return { title, version, upToDate: true };
}

export function AppUpdateCard({ embedded = false }: { embedded?: boolean }) {
  const store = useStore();
  const { appUpdate: state, devBuild } = useSettingsSelector(
    (s) => ({ appUpdate: s.host?.app_update, devBuild: s.host?.dev_build }),
    deepEqual,
  );
  const colorScheme = useColorScheme();
  const channelSetting = useRowState("updates.channel").value;
  const [running, setRunning] = useState<AppUpdateAction | null>(null);
  const [previous, setPrevious] = useState<PreviousBuild | null>(null);
  // Default-off Labs row (labs.previousBuild): off, the card reads no kept build and shows no row.
  const previousOn = useRowState("labs.previousBuild").value === true;
  const shown = Boolean(state) && previousOn;
  // Read on demand when the card shows: the host checks the kept build the rollback would take.
  useEffect(() => {
    if (!shown) return;
    let live = true;
    void store.previousBuild().then((next) => {
      if (live) setPrevious(next);
    });
    return () => {
      live = false;
    };
  }, [store, shown]);
  // Switch to cmux Classic: read once the card has the host's lists (null: this app did not replace Classic).
  const [classic, setClassic] = useState<ClassicSwitch | null>(null);
  const hasState = Boolean(state);
  useEffect(() => {
    if (!hasState) return;
    let live = true;
    void store.classicSwitch().then((next) => {
      if (live) setClassic(next);
    });
    return () => {
      live = false;
    };
  }, [store, hasState]);
  // The card arrives with the host's lists: after a blank first paint it fades in (shared/loadFade.ts).
  const fade = useLoadFade(Boolean(state));
  if (!state) return null;
  const run = async (action: AppUpdateAction) => {
    setRunning(action);
    await store.runAppUpdate(action);
    setRunning(null);
  };
  const progress = state.progress;
  const lastUpdated = state.schedule?.find((line) => !/next/i.test(line.id) && !/next check/i.test(line.label));

  if (embedded) {
    const channel = detectChannel(state.status, channelSetting, devBuild, state.track);
    const hero = parseHeroHeading(state.status, channel);
    const statusDetail = state.detail || (hero.upToDate ? "Up to date" : null);
    const appIconSrc = appIconFor(channel, colorScheme);
    return (
      <div
        className={fade ? `update-hero-block ${LOAD_FADE_CLASS}` : "update-hero-block"}
        data-card="app-update"
        data-phase={state.phase}
      >
        <div className="update-hero">
          <div className="update-meta">
            <div className="app-badge" data-channel={channel} aria-hidden="true">
              <img className="app-badge-icon" src={appIconSrc} alt="" width={40} height={40} draggable={false} />
            </div>
            <div className="update-meta-text">
              <div className="row-title update-hero-title">
                <span>{hero.title}</span>
                {hero.version && <span className="ver-pill">{hero.version}</span>}
                {/* The changelog sits by the version, not as its own row (Leo 2026-12-08). */}
                <ChangelogButton />
              </div>
              {(statusDetail || lastUpdated) && (
                <div className="row-help update-hero-sub">
                  {statusDetail && <span>{statusDetail}</span>}
                  {statusDetail && lastUpdated && <span aria-hidden="true"> · </span>}
                  {lastUpdated && (
                    <span>
                      {`${lastUpdated.label} `}
                      <span data-app-update-schedule={lastUpdated.id}>{lastUpdated.value}</span>
                    </span>
                  )}
                </div>
              )}
            </div>
          </div>
          <div className="row-control update-hero-actions">
            {state.actions.map((action, index) => {
              const primary = action.prominent || (index === 0 && action.id !== "cancel_download");
              return (
                <Button
                  variant={primary ? "solid" : "subtle"}
                  key={action.id}
                  type="button"
                  className={primary ? "button app-update-primary" : "button"}
                  data-app-update={action.id}
                  disabled={running !== null}
                  onClick={() => void run(action.id)}
                >
                  {action.title}
                </Button>
              );
            })}
          </div>
        </div>
        {progress !== undefined && (
          <div className="app-update-progress-row">
            <progress
              className="app-update-progress"
              data-app-update-progress=""
              max={100}
              value={progress === null ? undefined : Math.round(progress * 100)}
              aria-label={state.status}
            />
          </div>
        )}
        {state.prs && state.prs.groups.length > 0 && <AppUpdatePullRequests prs={state.prs} />}
        {previousOn && previous && (
          <PreviousBuildRow
            previous={previous}
            busy={running !== null}
            onGoBack={(build) => store.goBackToPreviousBuild(build)}
          />
        )}
        {classic && (
          <ClassicSwitchRow classic={classic} busy={running !== null} onSwitch={() => store.switchToClassic()} />
        )}
      </div>
    );
  }

  return (
    <section className={fade ? `group ${LOAD_FADE_CLASS}` : "group"} data-card="app-update" data-phase={state.phase}>
      <h3 className="group-title">{state.title}</h3>
      <div className="rows">
        <ActionRow title={state.status} help={state.detail ?? ""}>
          {state.actions.map((action) => (
            <Button
              variant={action.prominent ? "solid" : "subtle"}
              key={action.id}
              type="button"
              className={action.prominent ? "button app-update-prominent" : "button"}
              data-app-update={action.id}
              disabled={running !== null}
              onClick={() => void run(action.id)}
            >
              {action.title}
            </Button>
          ))}
        </ActionRow>
        {progress !== undefined && (
          <div className="app-update-progress-row">
            <progress
              className="app-update-progress"
              data-app-update-progress=""
              max={100}
              value={progress === null ? undefined : Math.round(progress * 100)}
              aria-label={state.status}
            />
          </div>
        )}
        {state.prs && state.prs.groups.length > 0 && <AppUpdatePullRequests prs={state.prs} />}
        {previousOn && previous && (
          <PreviousBuildRow
            previous={previous}
            busy={running !== null}
            onGoBack={(build) => store.goBackToPreviousBuild(build)}
          />
        )}
        {classic && (
          <ClassicSwitchRow classic={classic} busy={running !== null} onSwitch={() => store.switchToClassic()} />
        )}
        {lastUpdated && (
          <ActionRow key={lastUpdated.id} title={lastUpdated.label} help="">
            <span className="text-detail text-muted" data-app-update-schedule={lastUpdated.id}>
              {lastUpdated.value}
            </span>
          </ActionRow>
        )}
      </div>
    </section>
  );
}

type AppUpdatePRs = NonNullable<AppUpdateState["prs"]>;

/** "What's in this build" (Leo 2026-11-26: "hm do we display which prs go into which nightly maybe
 * that'd be useful per thing?"): the waiting update's PRs, every skipped nightly's included, grouped
 * by area, folded like the other cards' details. The host groups, orders and words it. */
function AppUpdatePullRequests({ prs }: { prs: AppUpdatePRs }) {
  const count = prs.groups.reduce((total, group) => total + group.items.length, 0);
  return (
    <details className="app-update-prs" data-app-update-prs="">
      <summary>{`${prs.title} (${count})`}</summary>
      {prs.groups.map((group) => (
        <section key={group.area ?? ""} data-app-update-prs-area={group.area ?? ""}>
          <h4 className="text-detail text-muted">{group.area || prs.other}</h4>
          <ul>
            {group.items.map((item) => (
              <li key={item.pr}>
                <a href={item.url} className="channel-link" data-app-update-pr={item.pr}>
                  {item.title}
                </a>
                <span className="text-muted font-mono">{` #${item.pr}`}</span>
                {item.author && <span className="text-muted">{` · ${item.author}`}</span>}
              </li>
            ))}
          </ul>
        </section>
      ))}
    </details>
  );
}
