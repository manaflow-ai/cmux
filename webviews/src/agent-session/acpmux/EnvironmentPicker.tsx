// Thin eager trigger shell for the composer environment picker. Keeps EnvironmentPickerContent
// (+ cascadeSubmenu, rowPresence, cloudLastSeen, cloudGate) out of agent-pane cold startup while
// preserving Alt+Cmd+1..9 shortcuts, openPicker automation, and hover/focus intent preloading.
import React, { Suspense, useCallback, useEffect, useRef, useState, useLayoutEffect } from "react";
import { useReleaseFlag } from "../../experiments/releaseFlags";
import { Button } from "../../ui/Button";
import { isMousePress } from "../../ui/pressRelease";
import { Tooltip } from "../../ui/Tooltip";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { useLocationShortcut } from "./composerControls";
import type { EnvironmentPickerContentProps } from "./EnvironmentPickerContent";
import {
  DevicesIcon,
  EnvironmentIcon,
  ServerIcon,
  type EnvironmentFaceStyle,
  type EnvironmentRows,
  type LastSeenLook,
  type MoveTarget,
  type RunRowDetails,
  type SavedEnvironmentRows,
} from "./environmentPickerIcons";
import { environmentDigit, environmentForDigit, orderEnvironments } from "./environments";
import { LazyEnvironmentPickerContent, preloadEnvironmentPicker } from "./lazyComposerPopups";
import { useLocationOpener } from "./locationPopover";

export {
  DevicesIcon,
  EnvironmentIcon,
  ServerIcon,
  type EnvironmentFaceStyle,
  type EnvironmentRows,
  type LastSeenLook,
  type MoveTarget,
  type RunRowDetails,
  type SavedEnvironmentRows,
};

export type EnvironmentPickerProps = Omit<
  EnvironmentPickerContentProps,
  "initialOpen" | "initialAlt" | "initialContextMenu"
>;

type InitialAction = {
  readonly open?: boolean;
  readonly altKey?: boolean;
  readonly contextMenu?: { readonly clientX: number; readonly clientY: number };
};

export function EnvironmentPicker(props: EnvironmentPickerProps) {
  const {
    label,
    menu,
    value,
    face,
    environments,
    current,
    onPick,
    runMode,
    closeOnTrustAsk = false,
    faceStyle = "label",
    rows = "combined",
    digits = true,
    card,
  } = props;

  const cloudOn = useReleaseFlag("cloudRelease");
  const control = useRef<HTMLSpanElement>(null);
  const [activated, setActivated] = useState(false);
  const [initialAction, setInitialAction] = useState<InitialAction>({});
  const shortcut = useLocationShortcut(menu);

  const effectiveEnvironments = cloudOn
    ? environments
    : environments.filter((environment) => environment.kind !== "cloud" || environment.id === current);

  const latest = useRef({
    environments: effectiveEnvironments,
    current,
    onPick,
    runMode: cloudOn ? runMode : undefined,
  });
  useLayoutEffect(() => {
    latest.current = {
      environments: effectiveEnvironments,
      current,
      onPick,
      runMode: cloudOn ? runMode : undefined,
    };
  });

  // Preserve Alt+Cmd+1..9 environment switching while closed, without loading the popup chunk.
  useEffect(() => {
    if (activated || !digits) return;
    const doc = control.current?.ownerDocument ?? document;
    const onKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
      const digit = environmentDigit(event);
      if (digit === undefined) return;
      const scope = control.current?.closest(".acpmux-composer, .nt-composer");
      const active = doc.activeElement;
      if (!(scope && active && scope.contains(active))) return;
      const ordered = orderEnvironments(latest.current.environments);
      const environment = environmentForDigit(ordered, digit);
      if (!environment || environment.id === latest.current.current) return;
      event.preventDefault();
      event.stopPropagation();
      const mode = latest.current.runMode;
      if (mode?.auto?.picked) mode.auto.onPick(false);
      if (mode && mode.mode !== "persistent") mode.onMode("persistent");
      latest.current.onPick(environment.id);
    };
    let attached = false;
    const attach = () => {
      if (attached) return;
      // ui-allow: Alt+Cmd+1..9 pick an environment while the composer has focus, like an app menu key.
      window.addEventListener("keydown", onKey, true);
      attached = true;
    };
    const detach = () => {
      if (!attached) return;
      window.removeEventListener("keydown", onKey, true);
      attached = false;
    };
    if (!isPageHidden(doc)) attach();
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else attach();
    }, doc);
    return () => {
      stopVisibility();
      detach();
    };
  }, [activated, digits]);

  const preload = useCallback(() => {
    void preloadEnvironmentPicker();
  }, []);

  const activateAndOpen = useCallback(
    (altKey = false) => {
      if (closeOnTrustAsk) return;
      void preloadEnvironmentPicker();
      setInitialAction({ open: true, altKey });
      setActivated(true);
    },
    [closeOnTrustAsk],
  );

  useLocationOpener(activated ? undefined : menu, () => activateAndOpen(false));

  const autoPicked = cloudOn && runMode?.auto?.picked === true;
  const fallback = (
    <Tooltip label={label + ": " + value} shortcut={shortcut}>
      <span
        ref={control}
        className="acpmux-location-picker"
        data-kind="computer"
        data-auto-look={autoPicked ? runMode?.auto?.look : undefined}
        data-face={faceStyle}
        data-rows={rows}
        data-machine-card={card ? "" : undefined}
        data-tooltip-shortcut={shortcut}
      >
        <Button
          bare
          type="button"
          className="acpmux-location-button ui-ghost ui-ghost-sm"
          aria-label={label + ": " + value}
          aria-expanded={false}
          aria-haspopup="dialog"
          onPointerEnter={preload}
          onFocus={preload}
          onPointerDown={(event) => {
            if (activated || !isMousePress(event)) return;
            activateAndOpen(event.altKey);
          }}
          onClick={(event) => {
            if (activated) return;
            activateAndOpen(event.altKey);
          }}
          onContextMenu={(event) => {
            if (activated) return;
            event.preventDefault();
            void preloadEnvironmentPicker();
            setInitialAction({ contextMenu: { clientX: event.clientX, clientY: event.clientY } });
            setActivated(true);
          }}
        >
          {face}
        </Button>
      </span>
    </Tooltip>
  );

  if (!activated) return fallback;

  return (
    <Suspense fallback={fallback}>
      <LazyEnvironmentPickerContent
        {...props}
        initialOpen={initialAction.open}
        initialAlt={initialAction.altKey}
        initialContextMenu={initialAction.contextMenu}
      />
    </Suspense>
  );
}
