declare global {
  interface Window {
    __CMUX_EMBED__?: boolean;
  }
}

/**
 * True when agent-engine web is embedded as a single pane inside CmuxNext
 * (`?cmuxEmbed=1` or `window.__CMUX_EMBED__ === true`), unless explicitly overridden
 * by `?cmuxMode=workspace`.
 */
export function isCmuxEmbedMode(): boolean {
  if (typeof window === "undefined") return false;
  try {
    const params = new URLSearchParams(window.location.search);
    if (params.get("cmuxMode") === "workspace" && params.get("cmuxEmbed") !== "1") {
      return false;
    }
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
