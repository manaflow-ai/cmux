// The background picker's scope (cx-t2x.5): Change Background… on a workspace opens the picker for
// that workspace, which can keep its own background over appearance.background.
import { Button } from "../../../ui/Button";
import { useEffect, useEffectEvent, useRef, useState } from "react";
import { useStore } from "../context";
import type { WorkspaceBackground } from "../ops";
import { t } from "../strings";
import { rangeFill } from "../format";
import { rangeDrag } from "../../../ui/rangeRelease";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/** The tile that clears a workspace's own background, so it follows All Workspaces again. */
export const FOLLOW_ID = "follow";

/** The workspace `id`'s own background, read once per workspace and again after an undo or redo
 * wrote it; null without a workspace or when the host has none. The setter records a saved value;
 * `read` is false until the host answered. */
export function useWorkspaceBackground(id: string | null) {
  const store = useStore();
  const [background, setBackground] = useState<WorkspaceBackground | null>(null);
  const [read, setRead] = useState(id === null);
  const [tracked, setTracked] = useState(() => ({ store, id }));
  if (tracked.store !== store || tracked.id !== id) {
    setTracked({ store, id });
    if (background !== null) setBackground(null);
    const nextRead = id === null;
    if (read !== nextRead) setRead(nextRead);
  }
  useEffect(() => {
    if (!id) return;
    let live = true;
    const read = () =>
      void store.workspaceBackground(id).then((reply) => {
        if (!live) return;
        setBackground(reply);
        setRead(true);
      });
    read();
    // An undo or redo put this workspace's background or tint back: show what it is now.
    const stop = store.onWorkspaceBackground((changed) => changed === id && read());
    return () => {
      live = false;
      stop();
    };
  }, [store, id]);
  return [background, setBackground, read] as const;
}

/** All Workspaces | This Workspace (<name>): which background the tiles choose. */
export function BackdropScopePicker({
  title,
  own,
  onChange,
}: {
  title: string;
  own: boolean;
  onChange: (own: boolean) => void;
}) {
  const choices = [
    { own: false, label: t("settingsWindow.backdropPicker.allWorkspaces") },
    { own: true, label: t("settingsWindow.backdropPicker.thisWorkspace", title) },
  ];
  return (
    <fieldset className="segmented backdrop-scope" aria-label={t("settingsWindow.backdropPicker.scope")}>
      {choices.map((choice) => (
        <label key={String(choice.own)} className="segment" data-checked={own === choice.own ? "" : undefined}>
          <input
            type="radio"
            name="backdrop-scope"
            aria-label={choice.label}
            checked={own === choice.own}
            onChange={() => onChange(choice.own)}
          />
          {choice.label}
        </label>
      ))}
    </fieldset>
  );
}

/** Where the slider rests while the workspace follows All Workspaces' opacity. */
const FOLLOW_OPACITY = 0.5;
/** How long keyboard steps pause before the tint is saved. */
const KEY_SAVE_MS = 400;
/** At 1 the window turns opaque and hides the art, like the host's cap. */
const MAX_OPACITY = 1;

/**
 * This Workspace's Opacity over art: the slider previews the tint while it moves (never written)
 * and saves it on release; Use All Workspaces clears it. It is the tint over the picture, however
 * low: readability comes from Opacity and Material, never from the picture.
 */
export function WorkspaceOpacity({
  background,
  onSaved,
}: {
  background: WorkspaceBackground;
  onSaved: (opacity: number | null) => void;
}) {
  const store = useStore();
  const [drag, setDrag] = useState<number | null>(null);
  const pending = useRef<number | null>(null);
  // A drag saves on release; keyboard steps save once they pause.
  const dragging = useRef(false);
  const keySaveCleanup = useRef<(() => void) | null>(null);
  const cancelKeySave = () => {
    keySaveCleanup.current?.();
    keySaveCleanup.current = null;
  };
  const stored = background.opacity ?? null;
  const save = async (opacity: number | null) => {
    if (await store.setWorkspaceOpacity(background.workspace, opacity)) onSaved(opacity);
    // The slider keeps the chosen value until the save answered, so it never snaps back.
    setDrag(null);
    store.previewWorkspaceBackground(background.workspace, undefined);
  };
  const release = () => {
    cancelKeySave();
    const next = pending.current;
    if (next === null) return;
    pending.current = null;
    void save(next);
  };
  // Closing Settings mid-change saves nothing and drops the preview.
  const onDragStart = useEffectEvent(() => {
    dragging.current = true;
  });
  const onDragEnd = useEffectEvent(() => {
    dragging.current = false;
    release();
  });
  const onLeave = useEffectEvent(() => {
    cancelKeySave();
    if (pending.current !== null) store.previewWorkspaceBackground(background.workspace, undefined);
  });
  useEffect(() => () => onLeave(), []);
  return (
    <div className="rows">
      <div className="row" data-workspace-opacity="">
        <div className="row-main">
          <div className="row-label">
            <div className="row-title" id="workspace-opacity-label">
              {t("settingsWindow.backdropPicker.workspaceOpacity")}
            </div>
            <div className="row-help">
              {stored === null && drag === null
                ? t("settingsWindow.backdropPicker.workspaceOpacityFollowsAll")
                : t("settingsWindow.backdropPicker.workspaceOpacityCovers")}
            </div>
          </div>
          <div className="row-control">
            <span className="number-editor">
              <input
                type="range"
                className="slider"
                min={0}
                max={MAX_OPACITY}
                step={0.05}
                value={drag ?? stored ?? FOLLOW_OPACITY}
                style={rangeFill(drag ?? stored ?? FOLLOW_OPACITY, 0, MAX_OPACITY)}
                aria-labelledby="workspace-opacity-label"
                onChange={(event) => {
                  const next = Number(event.currentTarget.value);
                  pending.current = next;
                  setDrag(next);
                  store.previewWorkspaceOpacity(background.workspace, next);
                  if (dragging.current) return;
                  cancelKeySave();
                  const startNow = Date.now();
                  const dueAt = startNow + KEY_SAVE_MS;
                  let timer: ReturnType<typeof setTimeout> | null = null;
                  let stopped = false;
                  const clearTimer = () => {
                    if (timer !== null) clearTimeout(timer);
                    timer = null;
                  };
                  let unsubscribe: () => void = () => {};
                  const cleanup = () => {
                    if (stopped) return;
                    stopped = true;
                    clearTimer();
                    unsubscribe();
                    if (keySaveCleanup.current === cleanup) keySaveCleanup.current = null;
                  };
                  const arm = (now: number) => {
                    if (stopped || isPageHidden()) return;
                    clearTimer();
                    const remaining = Math.max(0, dueAt - now);
                    // timeout: debounce keyboard slider steps before saving workspace opacity
                    timer = setTimeout(() => {
                      timer = null;
                      if (stopped) return;
                      const nowAt = Date.now();
                      if (dueAt - nowAt > 0) {
                        arm(nowAt);
                        return;
                      }
                      cleanup();
                      release();
                    }, remaining);
                  };
                  keySaveCleanup.current = cleanup;
                  unsubscribe = onPageVisibilityChange((hidden) => {
                    if (stopped) return;
                    if (hidden) clearTimer();
                    else arm(Date.now());
                  });
                  arm(startNow);
                }}
                // A drag on the thumb ends on its mouseup, with no pointerup (rangeRelease.ts).
                {...rangeDrag({
                  start: onDragStart,
                  end: onDragEnd,
                })}
              />
              {stored !== null && (
                <Button variant="ghost" size="sm" type="button" className="link-button" onClick={() => void save(null)}>
                  {t("settingsWindow.backdropPicker.workspaceOpacityUseAll")}
                </Button>
              )}
            </span>
          </div>
        </div>
      </div>
    </div>
  );
}
