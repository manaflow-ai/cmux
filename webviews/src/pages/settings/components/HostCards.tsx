// The Swift window's remaining cards, drawn by the page (R82 commit 4): the background picker
// (Appearance, where Change Background… lands), the terminal facts (Terminal) and the settings
// file with its problems (Advanced). Data comes from the host lists; writes run host ops or
// catalog actions, the palette's paths.
import { useEffect, useId, useLayoutEffect, useRef, useState } from "react";
import { Button } from "../../../ui/Button";
import { useSettingsState, useStore } from "../context";
import { settingsFileName } from "../format";
import { rowsByKey } from "../schema";
import { Icon } from "../icons";
import { locale, t } from "../strings";
import { CENTERED_FILL, PLACEMENT_KEY, placementKey, placementsValue, readPlacements } from "../backgroundPlacement";
import { useWindowColorScheme } from "../colorScheme";
import { ActionRow } from "./ActionRow";
import { ArtBrowser } from "./ArtBrowser";
import { BackdropLink, formatBytes } from "./BackdropLink";
import { BackgroundPlacementPreview } from "./BackgroundPlacementPreview";
import { BackdropScopePicker, FOLLOW_ID, useWorkspaceBackground, WorkspaceOpacity } from "./BackdropScope";
import { SettingRow } from "./SettingRow";
import { WallpaperSwitch } from "./WallpaperSwitch";
import { RecentBackgrounds } from "./RecentBackgrounds";
import { RECENTS_KEY, recentTiles, recentWrites } from "../recentBackgrounds";
import {
  DARK_KEY,
  FOLLOW_APPEARANCE,
  DYNAMIC_KEY,
  LIGHT_KEY,
  LOCATION_KEY,
  modeOf,
  SCHEDULE_KEY,
  WALLPAPER_KEYS,
  type WallpaperValues,
  isFixed,
  isShuffle,
  memoryValue,
  MEMORY_KEY,
  readMemory,
  rememberBackground,
} from "../wallpaperSwitch";
import { focusRingShown } from "../../../ui/focusModality";
import {
  BACKDROP_ROWS,
  BACKGROUND_KEY,
  BACKGROUND_OPACITY_KEY,
  MATERIAL_KEY,
  DISPLAY_ROWS,
  ROTATION_KEY,
  useBackdropsShown,
} from "../cardRows";

export { BACKDROP_ROWS, BACKGROUND_KEY, BACKGROUND_OPACITY_KEY, MATERIAL_KEY, ROTATION_KEY, useBackdropsShown };

/** Shuffle Paintings (cx-t2x.5): the art set, turning as often as appearance.backgroundRotation says. */
const DAILY_ID = "daily";
/** The person's desktop picture (BackdropSelection.desktopID), first in the picker. */
const DESKTOP_ID = "desktop";
/** The person's own images (BackdropUserImages.collection): removable, and shown in Finder. */
const YOURS = "yours";
/** `folder:<absolute path>`: the pictures in that folder, shuffled. */
const FOLDER_PREFIX = "folder:";
const folderName = (id: string) => id.slice(FOLDER_PREFIX.length).split("/").filter(Boolean).at(-1) ?? id;
/** How long the pointer or keyboard focus rests on a tile before the window shows it: sweeping
 * or tabbing across the grid previews nothing, so it fetches no full-size art. */
const PREVIEW_DWELL_MS = 150;

/** A tile's thumbnail; when the app answers none (a picture that is gone), an empty framed box
 * in place of the webview's broken-image mark. */
function BackdropThumb({ src }: { src: string }) {
  const [failed, setFailed] = useState<string | null>(null);
  if (failed === src) return <span className="backdrop-thumb backdrop-none" data-thumb-missing="" />;
  return <img className="backdrop-thumb" alt="" src={src} onError={() => setFailed(src)} />;
}

/**
 * Change Background… (cx-t2x.4): the art picker. Resting on a tile with the pointer or focus shows that
 * background in every window without writing it; a click keeps it; leaving restores the saved one.
 * Below the art, the Opacity slider previews the glass over it the same way. Plain glass ("None")
 * stays the default. Opened for a workspace, This Workspace makes the tiles choose that
 * workspace's own background (cx-t2x.5), shown while it is shown.
 */
/** `options`: under the Background shelf (Appearance > Background), only what the shelf does not
 * draw: Screen Saver, Shuffle Your Images and the last folder, where the picture sits (Fill or Fit),
 * Switch Automatically, how often a shuffle turns, each display's own background and rotation, and
 * Your Images. The Phase 1 overhaul (#71825) dropped this card from the page (Leo, 2026-12-10: "on
 * our sconsolidations, we lost a few options to customize the stuff"). */
export function Backdrops({
  focus = null,
  workspace = null,
  options = false,
}: {
  focus?: string | null;
  workspace?: string | null;
  options?: boolean;
}) {
  const store = useStore();
  // What a tile's badges say to VoiceOver (the ▶ of a video, the cloud of a pending download).
  // It stands in for the credit tooltip as VoiceOver's description; the credit stays the pointer's
  // tooltip, and a video's title already names the wallpaper.
  const describe = useId();
  const state = useSettingsState();
  const { host, rows } = state;
  const [browsing, setBrowsing] = useState(false);
  const [linking, setLinking] = useState(false);
  // What the person's own images take, and their folder (Shuffle Your Images is `folder:` it).
  const [usage, setUsage] = useState<{ bytes: number; folder: string | null } | null>(null);
  // The macOS screen saver's aerial (Use My Screen Saver); null when it is not one.
  const [screenSaver, setScreenSaver] = useState<{ id: string; pending: boolean } | null>(null);
  const dwell = useRef<ReturnType<typeof setTimeout> | null>(null);
  // How to end the running preview: the app's, or a workspace's.
  const previewing = useRef<(() => void) | null>(null);
  const [workspaceBackground, setWorkspaceBackground, workspaceRead] = useWorkspaceBackground(workspace);
  // All Workspaces until This Workspace is picked: Change Background… keeps choosing for every window.
  const [ownScope, setOwnScope] = useState(false);
  const own = ownScope ? workspaceBackground : null;
  const revealedTile = useRef(false);
  const revealing = useRef(false);
  useLayoutEffect(() => {
    if (focus !== BACKGROUND_KEY) revealedTile.current = false;
  }, [focus]);
  // The deep link reveals the saved tile once. Selecting another tile or switching scope
  // must keep focus and scroll where the person put them.
  const revealTile = (tile: HTMLButtonElement | null) => {
    if (!tile || revealedTile.current) return;
    revealedTile.current = true;
    tile.scrollIntoView?.({ block: "center" });
    // The reveal's own focus previews nothing: the tile is the saved background already, and a
    // preview here would race the person's first edit on the page (an opacity drag's preview).
    revealing.current = true;
    tile.focus({ preventScroll: true });
    revealing.current = false;
  };
  const backdrops = host?.backdrops ?? [];
  const cancelDwell = () => {
    if (dwell.current !== null) clearTimeout(dwell.current);
    dwell.current = null;
  };
  const preview = (id: string, delay: number) => {
    cancelDwell();
    dwell.current = setTimeout(() => {
      dwell.current = null;
      previewing.current?.();
      if (own) {
        const target = own.workspace;
        previewing.current = () => store.previewWorkspaceBackground(target, undefined);
        store.previewWorkspaceBackground(target, id === FOLLOW_ID ? null : id);
      } else {
        previewing.current = () => store.previewEnd(BACKGROUND_KEY);
        store.preview(BACKGROUND_KEY, id);
      }
    }, delay);
  };
  const endPreview = () => {
    cancelDwell();
    const end = previewing.current;
    previewing.current = null;
    end?.();
  };
  // Closing Settings or leaving Appearance mid-preview restores the saved background.
  const endOnLeave = useRef(endPreview);
  endOnLeave.current = endPreview;
  useEffect(() => () => endOnLeave.current(), []);
  // What the person's own images take, read again whenever their number changes.
  const ownCount = (host?.backdrops ?? []).filter((choice) => choice.collection === YOURS).length;
  useEffect(() => {
    if (ownCount === 0) return setUsage(null);
    let live = true;
    void store.backdropUsage().then((bytes) => live && setUsage(bytes));
    return () => {
      live = false;
    };
  }, [store, ownCount]);
  // Read again when the person is back from System Settings, where the screen saver is chosen.
  useEffect(() => {
    let live = true;
    const read = () => void store.screenSaverBackdrop().then((saver) => live && setScreenSaver(saver));
    read();
    window.addEventListener("focus", read);
    return () => {
      live = false;
      window.removeEventListener("focus", read);
    };
  }, [store]);
  // What each background mode last showed (appearance.backgroundMemory, in the settings file): when
  // the background leaves a mode's value (a shuffle for another kind, a picture for a mode, or a
  // folder at all), from this page or anywhere else while it is open, the value it left is kept, so
  // switching modes never loses Rotate's folder or Off's picture, in a new Settings page or after a
  // restart too. Picture to picture writes nothing, nor does only opening the page.
  const scheme = useWindowColorScheme();
  const background = rows.get(BACKGROUND_KEY);
  const appCurrent = ((background?.value ?? background?.default) as string | undefined) ?? "none";
  const memory = readMemory(rows.get(MEMORY_KEY)?.value);
  const seen = useRef<string | null>(null);
  useEffect(() => {
    if (!state.readable) return;
    const left = seen.current;
    seen.current = appCurrent;
    if (left === null || left === appCurrent) return;
    const kind = (id: string) => (isShuffle(id) ? "shuffle" : isFixed(id) ? "picture" : "mode");
    if (kind(left) === kind(appCurrent) && !left.startsWith(FOLDER_PREFIX)) return;
    const next = rememberBackground(memory, left);
    if (next) void store.set(MEMORY_KEY, memoryValue(next));
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- runs on a background change; memory is read as it is then
  }, [appCurrent, state.readable]);
  if (backdrops.length === 0) return null;
  const current = own ? (own.value ?? FOLLOW_ID) : appCurrent;
  // A workspace's tint is over its picture: with its own No wallpaper there is nothing for Opacity
  // over Art to change. A workspace that follows may still show a picture the page does not see
  // (a window's own, `appearance.set scope=window`), so it keeps the slider.
  const ownPicture = own !== null && own.value !== "none";
  const placementRow = rows.get(PLACEMENT_KEY)?.value;
  const opacity = rowsByKey.get(BACKGROUND_OPACITY_KEY);
  const material = rowsByKey.get(MATERIAL_KEY);
  const rotation = rowsByKey.get(ROTATION_KEY);
  // Shuffle Your Images: the folder the person's own images are in, once there are some.
  const yours = usage?.folder ? FOLDER_PREFIX + usage.folder : null;
  // A folder shuffled that is not Your Images: its own tile, chosen, by the folder's name. While
  // another mode is on, the last folder shuffled keeps its tile, so one click brings it back.
  const shownFolder = current.startsWith(FOLDER_PREFIX) ? current : memory.folder;
  const otherFolder = !own && shownFolder !== null && shownFolder !== yours ? shownFolder : null;
  const shuffles = current === DAILY_ID || current.startsWith(FOLDER_PREFIX);
  // Switch Automatically reads the app's keys; a workspace's own background is one picture.
  const read = (key: string) => {
    const row = rows.get(key);
    return (row?.value ?? row?.default ?? null) as unknown;
  };
  const switchValues: WallpaperValues = {
    background: appCurrent,
    light: (read(LIGHT_KEY) as string | null) ?? null,
    dark: (read(DARK_KEY) as string | null) ?? null,
    schedule: (read(SCHEDULE_KEY) as Record<string, string> | null) ?? null,
    dynamic: (read(DYNAMIC_KEY) as string | null) ?? "appearance",
    memory,
  };
  // The picture the window shows, so its place: Light & Dark previews and places the side drawn now
  // (the window's light or dark), keyed as the app keys it (placementKey: a dynamic wallpaper's file).
  // None: no picture, the desktop's own (not previewed here), a shuffle or a mode.
  const shownPicture =
    !own && current === FOLLOW_APPEARANCE
      ? ((read(scheme === "dark" ? DARK_KEY : LIGHT_KEY) as string | null) ?? "none")
      : current;
  const placementID = isFixed(shownPicture) && shownPicture !== DESKTOP_ID ? placementKey(shownPicture) : null;
  // A slot holds one picture that stays: the shuffles and macOS wallpapers still downloading are not one.
  const pictures = [
    { id: "none", title: t("settingsWindow.backdropPicker.none") },
    ...backdrops.filter((choice) => choice.downloaded !== false),
  ];
  const rotating = !own && modeOf(switchValues, backdrops) === "rotate";
  const rotationRow = rotation && <SettingRow row={rotation} focused={focus === ROTATION_KEY} inactive={!shuffles} />;
  const choose = async (id: string) => {
    cancelDwell();
    if (own) {
      const value = id === FOLLOW_ID ? null : id;
      if (await store.setWorkspaceBackground(own.workspace, value)) {
        setWorkspaceBackground({ ...own, value });
        // Saving dropped the host's preview; nothing is left to end.
        previewing.current = null;
      }
    } else {
      await store.set(BACKGROUND_KEY, id);
    }
    endPreview();
  };
  const chooseRecent = async (id: string) => {
    cancelDwell();
    // In order, stopping at a refusal: the background first, then sun mode off with it.
    for (const [key, value] of recentWrites(id, switchValues.dynamic)) {
      const result = await (value === null ? store.reset(key) : store.set(key, value));
      if (!result.ok) break;
    }
    endPreview();
  };
  // `attribution` null: the name alone (an Apple wallpaper). `video`: a moving wallpaper, marked
  // over its first frame. `pending`: a macOS wallpaper macOS has not downloaded, dimmed with a
  // cloud; a click opens the Wallpaper pane, which downloads it.
  const tile = (
    id: string,
    title: string,
    attribution: string | null,
    choice?: { video?: boolean; pending?: boolean },
  ) => {
    const pending = choice?.pending === true;
    // One title line under the thumbnail (macOS 15 tester, 2026-10-19: the wrapped credit lines under
    // each art tile overlapped and overwhelmed the grid); the full credit is the tile's tooltip.
    const credit =
      attribution === null || attribution === "" || attribution === title
        ? undefined
        : attribution.startsWith(title)
          ? attribution
          : `${title}\n${attribution}`;
    return (
      <button
        type="button"
        key={id}
        className={pending ? "backdrop-tile backdrop-pending" : "backdrop-tile"}
        aria-pressed={current === id}
        aria-label={title}
        aria-describedby={
          [choice?.video ? `${describe}-video` : null, pending ? `${describe}-pending` : null]
            .filter(Boolean)
            .join(" ") || undefined
        }
        /* tooltip-allow: what a click on a cloud tile does, or the credit the one-line tile drops */ title={
          pending ? t("settingsWindow.backdropPicker.downloadInSystemSettings") : credit
        }
        ref={focus === BACKGROUND_KEY && current === id && state.readable && workspaceRead ? revealTile : undefined}
        onClick={() => void (pending ? store.openWallpaperSettings() : choose(id))}
        onPointerEnter={pending ? undefined : () => preview(id, PREVIEW_DWELL_MS)}
        onPointerLeave={pending ? undefined : endPreview}
        onFocus={(event) =>
          !pending && !revealing.current && focusRingShown(event.currentTarget) && preview(id, PREVIEW_DWELL_MS)
        }
        onBlur={pending ? undefined : endPreview}
      >
        {id === "none" || id === FOLLOW_ID ? (
          <span className="backdrop-thumb backdrop-none" />
        ) : id === DAILY_ID || id.startsWith(FOLDER_PREFIX) ? (
          <span className="backdrop-thumb backdrop-none backdrop-choose" aria-hidden="true">
            ↻
          </span>
        ) : (
          <span className="backdrop-frame">
            {/* Encoded twice: the app decodes the URL path before splitting it on "/", then decodes
              the one segment, so a system: or file: id with slashes stays one segment. */}
            {/* An aerial macOS has not downloaded has no frame to show yet: an empty tile. */}
            {pending && choice?.video ? (
              <span className="backdrop-thumb backdrop-none" />
            ) : (
              <BackdropThumb src={`backdrop/${encodeURIComponent(encodeURIComponent(id))}`} />
            )}
            {pending && <Icon name="icloud.and.arrow.down" className="backdrop-download" />}
          </span>
        )}
        {choice?.video && (
          <span className="backdrop-badge" aria-hidden="true">
            ▶
          </span>
        )}
        <span className="backdrop-title">{title}</span>
      </button>
    );
  };
  // Art arrives grouped by collection (Dark Art, Museum Icons, Calm, Doré), each under its
  // title, then the person's own images ("Your images") and every macOS wallpaper ("Apple
  // Wallpapers"). The desktop picture is drawn first instead, in the top row.
  const groups: Array<{ key: string; title: string | null; choices: typeof backdrops }> = [];
  // The desktop picture leads the picker (Leo: "use my wallpaper stuff ... stick it wayyy up there").
  const desktop = backdrops.find((choice) => choice.id === DESKTOP_ID);
  const saverChoice = screenSaver ? backdrops.find((choice) => choice.id === screenSaver.id) : undefined;
  for (const choice of backdrops) {
    if (choice.id === DESKTOP_ID) continue;
    const key = choice.collection ?? "";
    const last = groups[groups.length - 1];
    if (last && last.key === key) last.choices.push(choice);
    else groups.push({ key, title: choice.collection_title ?? null, choices: [choice] });
  }
  const switchRow = !own && (
    <WallpaperSwitch
      values={switchValues}
      choices={pictures}
      location={(read(LOCATION_KEY) as string | null) ?? null}
      yoursFolder={usage?.folder ?? null}
      disabled={!state.readable}
      onWrite={(writes, label) =>
        store.trackAppearance(
          WALLPAPER_KEYS,
          async () => {
            // In order, stopping at a refusal: Background is written after the pictures it names.
            for (const [key, value] of writes) {
              const result = await (value === null ? store.reset(key) : store.set(key, value));
              if (!result.ok) break;
            }
          },
          { label },
        )
      }
      onLocation={(value) => (value === null ? store.reset(LOCATION_KEY) : store.set(LOCATION_KEY, value))}
      onChooseFolder={() => store.chooseBackdropFolder()}
      rotation={rotating ? rotationRow : undefined}
    />
  );
  // Where the one picture shown lies (appearance.backgroundPlacement): for All Workspaces' own
  // picture; a shuffle, a mode or a workspace's own background has none to place here.
  const placementPreview = !own && placementID !== null && (
    <BackgroundPlacementPreview
      src={`backdrop/${encodeURIComponent(encodeURIComponent(shownPicture))}`}
      value={readPlacements(placementRow)[placementID] ?? CENTERED_FILL}
      disabled={!state.readable}
      onPlace={(next) => {
        const value = placementsValue(placementRow, placementID, next);
        void (value === null ? store.reset(PLACEMENT_KEY) : store.set(PLACEMENT_KEY, value));
      }}
    />
  );
  const ownImagesBar = (
    <div className="backdrop-own-bar">
      {usage !== null && (
        <span className="row-help">{t("settingsWindow.backdropPicker.usage", formatBytes(usage.bytes, locale()))}</span>
      )}
      <Button type="button" className="button" onClick={() => store.revealBackdropImage()}>
        {t("settingsWindow.showInFinder")}
      </Button>
    </div>
  );
  const ownTile = (choice: (typeof backdrops)[number]) => (
    <div className="backdrop-own" key={choice.id}>
      {tile(choice.id, choice.title, choice.attribution, {
        video: choice.video,
        pending: choice.downloaded === false,
      })}
      {/* The background in use stays: removing it would leave the window blank. */}
      <Button
        variant="ghost"
        size="sm"
        icon
        type="button"
        className="icon-button backdrop-remove"
        aria-label={t("settingsWindow.backdropPicker.remove", choice.title)}
        disabled={current === choice.id}
        onClick={() =>
          void store
            .removeBackdropImage(choice.id)
            .then((bytes) => setUsage((now) => (bytes === null ? null : { bytes, folder: now?.folder ?? null })))
        }
      >
        ×
      </Button>
    </div>
  );
  if (options) {
    // The shelf draws None, Desktop, the recents, Daily Art, Upload, Link and Folder: these are the rest.
    const yourImages = groups.find((group) => group.key === YOURS);
    const displayRows = DISPLAY_ROWS.map((key) => rowsByKey.get(key)).filter((row) => row !== undefined);
    const sources = screenSaver !== null || yours !== null || otherFolder !== null;
    return (
      <div className="backdrop-options" data-card="backdrop-options">
        <span id={`${describe}-video`} hidden>
          {t("settingsWindow.backdropPicker.video")}
        </span>
        <span id={`${describe}-pending`} hidden>
          {t("settingsWindow.backdropPicker.downloadInSystemSettings")}
        </span>
        {sources && (
          <div className="backdrop-grid">
            {screenSaver &&
              tile(screenSaver.id, t("settingsWindow.backdropPicker.screenSaver"), saverChoice?.title ?? null, {
                video: true,
                pending: screenSaver.pending,
              })}
            {yours &&
              tile(
                yours,
                t("settingsWindow.backdropPicker.shuffleYours"),
                t("settingsWindow.backdropPicker.shuffleYoursHelp"),
              )}
            {otherFolder &&
              tile(
                otherFolder,
                t("settingsWindow.backdropPicker.shufflingFolder", folderName(otherFolder)),
                otherFolder.slice(FOLDER_PREFIX.length),
              )}
          </div>
        )}
        {placementPreview}
        {switchRow}
        <div className="rows">
          {!rotating && rotationRow}
          {displayRows.map((row) => (
            <SettingRow key={row.key} row={row} focused={focus === row.key} />
          ))}
        </div>
        {yourImages && (
          <div className="backdrop-group" data-collection={YOURS}>
            {yourImages.title && <h4 className="row-help backdrop-group-title">{yourImages.title}</h4>}
            {ownImagesBar}
            <div className="backdrop-grid">{yourImages.choices.map(ownTile)}</div>
          </div>
        )}
      </div>
    );
  }
  return (
    <section className="group" data-card="backdrop">
      <h3 className="group-title">{t("settingsWindow.backdropPicker.title")}</h3>
      {/* Hidden: read only as a tile's description, never as text of their own in the card. */}
      <span id={`${describe}-video`} hidden>
        {t("settingsWindow.backdropPicker.video")}
      </span>
      <span id={`${describe}-pending`} hidden>
        {t("settingsWindow.backdropPicker.downloadInSystemSettings")}
      </span>
      {/* The backgrounds shown before, one click each (the app's, so All Workspaces only). */}
      {!own && (
        <RecentBackgrounds
          tiles={recentTiles(rows.get(RECENTS_KEY)?.value, appCurrent, backdrops, {
            shuffle: t("settingsWindow.backdropPicker.shufflePaintings"),
            none: t("settingsWindow.backdropPicker.none"),
            appearance: t("settingsWindow.wallpaperSwitch.appearance"),
            schedule: t("settingsWindow.wallpaperSwitch.schedule"),
          })}
          disabled={!state.readable}
          onChoose={chooseRecent}
        />
      )}
      {/* The happy path first: one background for every window, or one that turns on its own. */}
      <div className="backdrop-grid">
        {/* The person's own desktop picture and screen saver first: the quickest way to a background. */}
        {desktop && tile(desktop.id, desktop.title, desktop.attribution)}
        {screenSaver &&
          tile(screenSaver.id, t("settingsWindow.backdropPicker.screenSaver"), saverChoice?.title ?? null, {
            video: true,
            pending: screenSaver.pending,
          })}
        {own &&
          tile(
            FOLLOW_ID,
            t("settingsWindow.backdropPicker.followAll"),
            t("settingsWindow.backdropPicker.followAllHelp"),
          )}
        {tile("none", t("settingsWindow.backdropPicker.none"), t("settingsWindow.backdropPicker.none"))}
        {tile(
          DAILY_ID,
          t("settingsWindow.backdropPicker.shufflePaintings"),
          t("settingsWindow.backdropPicker.shufflePaintingsHelp"),
        )}
        {/* Folders shuffle for All Workspaces; a workspace picks its own images below. */}
        {!own &&
          yours &&
          tile(
            yours,
            t("settingsWindow.backdropPicker.shuffleYours"),
            t("settingsWindow.backdropPicker.shuffleYoursHelp"),
          )}
        {otherFolder &&
          tile(
            otherFolder,
            t("settingsWindow.backdropPicker.shufflingFolder", folderName(otherFolder)),
            otherFolder.slice(FOLDER_PREFIX.length),
          )}
        {/* These set the background for All Workspaces; this workspace picks its own images below. */}
        {!own && (
          <>
            <button type="button" className="backdrop-tile" onClick={() => void store.chooseBackdropFolder()}>
              <span className="backdrop-thumb backdrop-none backdrop-choose" aria-hidden="true">
                ▦
              </span>
              <span className="backdrop-title">{t("settingsWindow.backdropPicker.shuffleFolder")}</span>
              <span className="row-help">{t("settingsWindow.backdropPicker.shuffleFolderHelp")}</span>
            </button>
            <button type="button" className="backdrop-tile" onClick={() => void store.chooseBackdropImage()}>
              <span className="backdrop-thumb backdrop-none backdrop-choose" aria-hidden="true">
                +
              </span>
              <span className="backdrop-title">{t("settingsWindow.backdropPicker.chooseImage")}</span>
              <span className="row-help">{t("settingsWindow.backdropPicker.dropHint")}</span>
            </button>
            <button
              type="button"
              className="backdrop-tile"
              aria-expanded={browsing}
              onClick={() => setBrowsing((open) => !open)}
            >
              <span className="backdrop-thumb backdrop-none backdrop-choose" aria-hidden="true">
                ⌕
              </span>
              <span className="backdrop-title">{t("settingsWindow.artBrowser.open")}</span>
              <span className="row-help">{t("settingsWindow.artBrowser.help")}</span>
            </button>
            <button
              type="button"
              className="backdrop-tile"
              aria-expanded={linking}
              onClick={() => setLinking((open) => !open)}
            >
              <span className="backdrop-thumb backdrop-none backdrop-choose" aria-hidden="true">
                ↓
              </span>
              <span className="backdrop-title">{t("settingsWindow.backdropPicker.fromLink")}</span>
              <span className="row-help">{t("settingsWindow.backdropPicker.fromLinkHelp")}</span>
            </button>
          </>
        )}
      </div>
      {/* Secondary: Change Background… opens on All Workspaces; one workspace may keep its own. */}
      {workspaceBackground && (
        <BackdropScopePicker
          title={workspaceBackground.title}
          own={own !== null}
          onChange={(choice) => {
            endPreview();
            setOwnScope(choice);
          }}
        />
      )}
      {placementPreview}
      {/* Below the first tiles, so an editor opening never moves them. */}
      {switchRow}
      {own && ownPicture && (
        <WorkspaceOpacity background={own} onSaved={(saved) => setWorkspaceBackground({ ...own, opacity: saved })} />
      )}
      <div className="rows">
        {/* How often the shuffle turns: the app's, so only for All Workspaces. Off without a shuffle,
          but still here, so search and a deep link find it. */}
        {!own && !rotating && rotationRow}
        {!own && opacity && <SettingRow row={opacity} focused={focus === BACKGROUND_OPACITY_KEY} />}
        {/* The window's other control, on either scope: Frosted, Glass, Clear Glass (the desktop
          through the wallpaper) or None. It replaces the Window Glass switch, which set Clear Glass. */}
        {material && <SettingRow row={material} focused={focus === MATERIAL_KEY} />}
      </div>
      {browsing && !own && <ArtBrowser onClose={() => setBrowsing(false)} />}
      {linking && !own && <BackdropLink onClose={() => setLinking(false)} />}
      {groups.map((group) => (
        <div key={group.key || "other"} className="backdrop-group" data-collection={group.key || undefined}>
          {group.title && <h4 className="row-help backdrop-group-title">{group.title}</h4>}
          {group.key === YOURS && ownImagesBar}
          <div className="backdrop-grid">
            {group.choices.map((choice) =>
              choice.collection === "apple"
                ? tile(choice.id, choice.title, null, { pending: choice.downloaded === false })
                : choice.collection === YOURS
                  ? ownTile(choice)
                  : tile(choice.id, choice.title, choice.attribution, {
                      video: choice.video,
                      pending: choice.downloaded === false,
                    }),
            )}
          </div>
        </div>
      ))}
    </section>
  );
}

export function TerminalInfo() {
  const { host } = useSettingsState();
  if (!host?.terminal) return null;
  return (
    <section className="group" data-card="terminal">
      <div className="rows">
        <ActionRow title={t("settingsWindow.ghosttyConfig")} help="">
          <span className="row-help selectable">{host.terminal.ghostty_config}</span>
        </ActionRow>
        <ActionRow title={t("settingsWindow.shellIntegration")} help="">
          <span className="row-help selectable">
            {host.terminal.shell_integration ?? t("settingsWindow.shellIntegrationUnknown")}
          </span>
        </ActionRow>
      </div>
    </section>
  );
}

export function AdvancedInfo() {
  const store = useStore();
  const { host, problems } = useSettingsState();
  return (
    <>
      {host?.settings_file && (
        <section className="group" data-card="advanced">
          <h3 className="group-title">Configuration</h3>
          <div className="rows">
            {/* One row: the file's path, Show in Finder and Open (Leo 2026-12-08: the separate Open
                cmux-next.json card merged in). */}
            <ActionRow title={t("settingsWindow.settingsFile")} help="">
              <span className="row-help selectable" data-settings-file="">
                {host.settings_file}
              </span>
              <Button
                type="button"
                className="button"
                data-settings-file-action="reveal"
                onClick={() => store.revealSettingsFile()}
              >
                {t("settingsWindow.showInFinder")}
              </Button>
              <Button
                type="button"
                className="button"
                data-settings-file-action="open"
                onClick={() => store.openNative("cmuxJSON")}
              >
                {t("settingsPage.settingsFile.open")}
              </Button>
            </ActionRow>
          </div>
        </section>
      )}
      {problems.length > 0 && (
        <section className="group" data-card="problems">
          <h3 className="group-title">{t("settingsWindow.problems", settingsFileName(host))}</h3>
          <div className="rows">
            {problems.map((problem, index) => (
              <div className="row selectable" key={`${problem.path}-${index}`} data-problem="">
                <div className="row-title">{problem.path || settingsFileName(host)}</div>
                <div className="row-help">{problem.message}</div>
              </div>
            ))}
          </div>
        </section>
      )}
    </>
  );
}
