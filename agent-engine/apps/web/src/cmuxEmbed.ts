declare global {
  interface Window {
    __CMUX_EMBED__?: boolean;
  }
}

/**
 * True when agent-engine web is embedded as a trajectory-only chat pane inside
 * CmuxNext (`?cmuxEmbed=1` or `window.__CMUX_EMBED__ === true`).
 *
 * Embedded mode never mounts the standalone sidebar, workspace header,
 * onboarding/welcome flow, command palette, or drawers — cmux owns all
 * window/workspace/sidebar/tab chrome and uses agent-engine strictly for the
 * chat trajectory and composer.
 */
export function isCmuxEmbedMode(): boolean {
  if (typeof window === "undefined") return false;
  try {
    const params = new URLSearchParams(window.location.search);
    if (params.get("cmuxEmbed") === "1") {
      return true;
    }
  } catch {
    // Ignore invalid location search strings.
  }
  return (
    window.__CMUX_EMBED__ === true ||
    (typeof document !== "undefined" && document.documentElement.dataset.cmuxEmbed === "true")
  );
}

/**
 * Reads optional trajectory launch parameters supplied by `AgentPaneView`
 * (`?cmuxEmbed=1&cwd=...&threadId=...`).
 */
export function getCmuxEmbedParams(): { cwd: string | null; threadId: string | null } {
  if (typeof window === "undefined") {
    return { cwd: null, threadId: null };
  }
  try {
    const params = new URLSearchParams(window.location.search);
    const cwd = params.get("cwd")?.trim() || null;
    const threadId = params.get("threadId")?.trim() || null;
    return { cwd, threadId };
  } catch {
    return { cwd: null, threadId: null };
  }
}

/**
 * Applies embed attributes and listens for live theme updates injected onto
 * `document.documentElement` by `CmuxNext` (`WebTheme.swift` sets `--cmux-*`,
 * `color-scheme`, and `data-cmux-see-through`).
 */
export function startCmuxHostThemeSync(): () => void {
  if (typeof window === "undefined" || typeof document === "undefined") {
    return () => {};
  }
  const root = document.documentElement;
  if (isCmuxEmbedMode()) {
    root.dataset.cmuxEmbed = "true";
  }

  const syncHostAppearance = () => {
    const explicitAppearance = root.dataset.cmuxAppearance;
    if (explicitAppearance === "dark" || explicitAppearance === "light") {
      root.classList.toggle("dark", explicitAppearance === "dark");
    } else {
      const colorScheme = root.style.colorScheme?.trim().toLowerCase();
      if (colorScheme === "dark" || colorScheme === "light") {
        root.classList.toggle("dark", colorScheme === "dark");
      }
    }
    if (root.hasAttribute("data-cmux-see-through")) {
      root.style.backgroundColor = "transparent";
    }
  };

  syncHostAppearance();

  const observer = new MutationObserver(() => {
    syncHostAppearance();
  });
  observer.observe(root, {
    attributes: true,
    attributeFilter: ["style", "data-cmux-see-through", "data-cmux-appearance"],
  });

  const onThemeEvent = () => {
    syncHostAppearance();
  };
  window.addEventListener("cmux:theme-change", onThemeEvent);

  return () => {
    observer.disconnect();
    window.removeEventListener("cmux:theme-change", onThemeEvent);
  };
}
