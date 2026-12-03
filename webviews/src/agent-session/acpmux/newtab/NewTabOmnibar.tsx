// Unified New Tab Omnibar (1:1 with native BrowserChromeView + 2px inset focus outline).
// Components only in this module so Vite React Fast Refresh updates cleanly without invalidation.
import React, { useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from "react";
import { focusRoute } from "../../../ui/focusRoute";
import { onVisualViewport } from "../../../ui/visualViewportBox";
import { iconLayers } from "../icons/iconLayers";
import { MISSING_ICON, resolveIcon } from "../icons/iconPack";
import { useIcons } from "../icons/iconsContextModel";
import { FOCUS_LOCATION_EVENT } from "../newTabModel";
import type { OmnibarContext } from "../omnibar";
import {
  buildSuggestions,
  fitIconToPixelGrid,
  PROFILE_COLOR_FILLS,
  profileMonogram,
  resolveOmnibarPalette,
  type NewTabToolbarMenuButton,
  type NewTabToolbarMenuRect,
  type ResolvedOmnibarPalette,
  type SuggestionItem,
} from "./newTabOmnibarModel";
import { canonicalAddress, isAddress } from "./screenModel";
import "./newTabOmnibar.css";

function PixelFittedIcon({
  name,
  size,
  boxSize,
  centerMode = "ink",
}: {
  name: string;
  size: number;
  boxSize?: number;
  centerMode?: "ink" | "frame";
}) {
  const { pack, accent } = useIcons();
  const id = useId().replace(/[^\w-]/g, "");
  const dpr = typeof window !== "undefined" && window.devicePixelRatio > 0 ? window.devicePixelRatio : 2;
  const fitted = useMemo(() => {
    const layers = resolveIcon(pack, name, "line", accent) ?? resolveIcon(pack, MISSING_ICON, "line", accent) ?? [];
    return fitIconToPixelGrid(layers, size, dpr, boxSize, centerMode);
  }, [pack, name, accent, size, dpr, boxSize, centerMode]);

  return (
    <svg
      viewBox={fitted.viewBox}
      width={fitted.width}
      height={fitted.height}
      data-icon={name}
      aria-hidden="true"
      focusable="false"
    >
      {iconLayers(fitted.layers, `nt-omni-${id}`)}
    </svg>
  );
}

type OmnibarProps = {
  omnibar?: OmnibarContext;
  onOpen(url: string, how?: { beside?: boolean }): void;
  onSearch(text: string, how?: { beside?: boolean }): void;
  onJump(target: "tab" | "workspace" | "closed", id: string): void;
  onToolbarMenu?(button: NewTabToolbarMenuButton, rect: NewTabToolbarMenuRect): void;
};

export function NewTabOmnibar({ omnibar, onOpen, onSearch, onJump, onToolbarMenu }: OmnibarProps) {
  const [value, setValue] = useState("");
  const [focused, setFocused] = useState(false);
  const [open, setOpen] = useState(false);
  const [selected, setSelected] = useState(0);
  const [palette, setPalette] = useState<ResolvedOmnibarPalette | null>(null);
  const probeRef = useRef<HTMLSpanElement | null>(null);
  const inputRef = useRef<HTMLInputElement | null>(null);
  const anchorRef = useRef<HTMLDivElement | null>(null);
  const listId = useId();

  // Compute exact AddressBarSurface + OmnibarInk colors from CSS-resolved theme variables.
  useLayoutEffect(() => {
    const probe = probeRef.current;
    if (!probe) return;
    let rafId = 0;
    const sync = () => {
      const next = resolveOmnibarPalette(probe);
      if (next) setPalette(next);
    };
    sync();
    rafId = requestAnimationFrame(sync);

    const obs = new MutationObserver(() => {
      cancelAnimationFrame(rafId);
      rafId = requestAnimationFrame(sync);
    });
    obs.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["style", "data-theme", "class", "data-cmux-see-through"],
    });
    if (document.head) {
      obs.observe(document.head, { childList: true, subtree: true, characterData: true });
    }
    const shell = probe.closest(".acpmux-shell");
    if (shell) {
      obs.observe(shell, { attributes: true, attributeFilter: ["style", "class", "data-theme"] });
    }
    const onTheme = () => sync();
    window.addEventListener("cmux-theme", onTheme);
    const mq = window.matchMedia?.("(prefers-color-scheme: dark)");
    mq?.addEventListener?.("change", sync);
    return () => {
      cancelAnimationFrame(rafId);
      obs.disconnect();
      window.removeEventListener("cmux-theme", onTheme);
      mq?.removeEventListener?.("change", sync);
    };
  }, []);

  const rows = useMemo(() => buildSuggestions(value, omnibar), [value, omnibar]);
  const activeIndex = rows.length > 0 ? Math.min(selected, rows.length - 1) : -1;

  // Active browser profile: host sends Default first (AgentPaneNewTab.swift:341); fallback matches native Default.
  const activeProfile = omnibar?.profiles?.[0] ?? { id: "default", name: "Default" };
  const activeMonogram = profileMonogram(activeProfile.name);
  const profileFill = activeProfile.color ? PROFILE_COLOR_FILLS[activeProfile.color.toLowerCase()] : undefined;

  // Cmd-L (FOCUS_LOCATION_EVENT) focuses this omnibar with the inset focus outline (matches Chromium).
  useEffect(() => {
    const onFocusLocation = (event: Event) => {
      event.stopImmediatePropagation();
      focusRoute(inputRef.current, "person", "Cmd-L focuses the New Tab omnibar");
      inputRef.current?.select();
      setSelected(0);
    };
    window.addEventListener(FOCUS_LOCATION_EVENT, onFocusLocation, true);
    return () => window.removeEventListener(FOCUS_LOCATION_EVENT, onFocusLocation, true);
  }, []);

  // Close dropdown on click outside.
  useEffect(() => {
    if (!open) return;
    const onPointerDown = (event: PointerEvent) => {
      if (!anchorRef.current?.contains(event.target as Node)) {
        setOpen(false);
      }
    };
    window.addEventListener("pointerdown", onPointerDown, true);
    return () => window.removeEventListener("pointerdown", onPointerDown, true);
  }, [open]);

  const commitRow = (row: SuggestionItem, beside = false) => {
    const how = beside ? { beside: true } : undefined;
    setOpen(false);
    switch (row.kind) {
      case "open":
      case "history":
        onOpen(row.url, how);
        break;
      case "search":
        onSearch(row.query, how);
        break;
      case "tab":
        onJump("tab", row.tabId);
        break;
    }
  };

  const handleSubmit = (event: React.FormEvent) => {
    event.preventDefault();
    const row = activeIndex >= 0 ? rows[activeIndex] : undefined;
    if (row && (value.trim().length > 0 || activeIndex >= 0)) {
      commitRow(row, false);
      return;
    }
    const trimmed = value.trim();
    if (!trimmed) return;
    setOpen(false);
    if (isAddress(trimmed)) onOpen(canonicalAddress(trimmed));
    else onSearch(trimmed);
  };

  const handleKeyDown = (event: React.KeyboardEvent<HTMLInputElement>) => {
    if (event.key === "Escape") {
      event.preventDefault();
      if (open) {
        setOpen(false);
      } else {
        inputRef.current?.blur(); // focus-route: Escape blurs the omnibar field on user key press
      }
      return;
    }
    if (event.key === "ArrowDown") {
      event.preventDefault();
      setOpen(true);
      setSelected((prev) => (rows.length === 0 ? 0 : (prev + 1) % rows.length));
      return;
    }
    if (event.key === "ArrowUp") {
      event.preventDefault();
      setOpen(true);
      setSelected((prev) => (rows.length === 0 ? 0 : (prev - 1 + rows.length) % rows.length));
      return;
    }
    if (event.key === "Enter" && event.altKey && activeIndex >= 0 && rows[activeIndex]) {
      event.preventDefault();
      commitRow(rows[activeIndex]!, true);
    }
  };

  const leadIcon = value.trim() && isAddress(value.trim()) ? "browser" : "browser.omnibox.search";
  const showDropdown = open && rows.length > 0;

  // Exact Default-density icon boxes from tokens.rs:350-416:
  // toolbarGlyphSize=22.5, omnibarIconSize=18, omnibarExtensionsGlyphSize=27, omnibarMoreGlyphSize=20, buttonSize=30.
  const buttonBox = 30;
  const navIconSize = 22.5;
  const searchIconSize = 18;
  const extIconSize = 27;
  const moreIconSize = 20;

  const paletteStyle = palette
    ? ({
        "--nt-omni-toolbar-bg": palette.toolbarBg,
        "--nt-omni-rest": palette.rest,
        "--nt-omni-hover": palette.hover,
        "--nt-omni-card": palette.card,
        "--nt-omni-row-selected": palette.rowSelected,
        "--nt-omni-primary": palette.primary,
        "--nt-omni-placeholder": palette.placeholder,
        "--nt-omni-bar-icon": palette.barIcon,
        "--nt-omni-toolbar-icon": palette.toolbarIcon,
        "--nt-omni-results-icon": palette.resultsIcon,
        "--nt-omni-focus-ring": palette.focusRing,
      } as React.CSSProperties)
    : undefined;

  const profileInk = palette
    ? activeProfile.color
      ? palette.profileInkForColor(activeProfile.color)
      : palette.profileInk
    : undefined;

  const profileStyle =
    profileFill || palette
      ? ({
          ...(profileFill
            ? { "--nt-omni-profile-plate": `light-dark(${profileFill.light}, ${profileFill.dark})` }
            : palette
              ? { "--nt-omni-profile-plate": palette.profilePlate }
              : {}),
          ...(profileInk ? { "--nt-omni-profile-ink": profileInk } : {}),
        } as React.CSSProperties)
      : undefined;

  const openToolbarMenu = (button: NewTabToolbarMenuButton, event: React.MouseEvent<HTMLButtonElement>) => {
    const raw = event.currentTarget.getBoundingClientRect();
    const box = onVisualViewport({ left: raw.left, top: raw.top, right: raw.right, bottom: raw.bottom }, window);
    onToolbarMenu?.(button, {
      x: box.left,
      y: box.top,
      width: Math.max(1, box.right - box.left),
      height: Math.max(1, box.bottom - box.top),
    });
  };

  return (
    <header className="nt-omnibar-top" style={paletteStyle} aria-label="Omnibar">
      <span ref={probeRef} className="nt-omnibar-probe" aria-hidden="true" />
      <div className="nt-omnibar-nav-group">
        <button type="button" className="nt-omnibar-tbtn" disabled aria-label="Back">
          <PixelFittedIcon name="browser.toolbar.back" size={navIconSize} boxSize={buttonBox} />
        </button>
        <button type="button" className="nt-omnibar-tbtn" disabled aria-label="Forward">
          <PixelFittedIcon name="browser.toolbar.forward" size={navIconSize} boxSize={buttonBox} />
        </button>
        {/* retry-prompt-ok: the toolbar's Reload command, not a retry prompt */}
        <button type="button" className="nt-omnibar-tbtn" aria-label="Reload">
          <PixelFittedIcon name="browser.toolbar.reload" size={navIconSize} boxSize={buttonBox} />
        </button>
      </div>

      <div
        ref={anchorRef}
        className="nt-omnibar-anchor"
        data-focused={focused ? "true" : undefined}
        data-open={showDropdown ? "true" : undefined}
      >
        <form className="nt-omnibar-form" onSubmit={handleSubmit}>
          <button
            type="button"
            className="nt-omnibar-lead"
            aria-label="Focus address bar"
            tabIndex={-1}
            onClick={() => {
              focusRoute(inputRef.current, "person", "clicking the omnibar search icon focuses the field");
              setSelected(0);
              if (value.trim()) setOpen(true);
            }}
          >
            <PixelFittedIcon name={leadIcon} size={searchIconSize} boxSize={22.5} centerMode="frame" />
          </button>

          <input
            ref={inputRef}
            type="text"
            className="nt-omnibar-input"
            value={value}
            placeholder="Search or enter address"
            aria-label="Address bar"
            role="combobox"
            aria-autocomplete="list"
            aria-expanded={showDropdown}
            aria-controls={showDropdown ? listId : undefined}
            aria-activedescendant={showDropdown && activeIndex >= 0 ? `${listId}-opt-${activeIndex}` : undefined}
            spellCheck={false}
            autoComplete="off"
            autoCorrect="off"
            autoCapitalize="off"
            data-lpignore="true"
            data-1p-ignore="true"
            onFocus={() => {
              setFocused(true);
              setSelected(0);
              if (value.trim()) setOpen(true);
            }}
            onBlur={() => {
              setFocused(false);
              setOpen(false);
            }}
            onChange={(event) => {
              const next = event.target.value;
              setValue(next);
              setSelected(0);
              setOpen(next.trim().length > 0);
            }}
            onKeyDown={handleKeyDown}
          />
        </form>

        {showDropdown && (
          <div className="nt-omnibar-card">
            <div id={listId} className="nt-omnibar-rows" role="listbox" aria-label="Omnibar suggestions">
              {rows.map((row, index) => {
                const isSel = index === activeIndex;
                // SuggestionRowView.swift:125-134: no detail on search/navigate; host after " - " on page rows.
                const detail = row.kind === "history" || row.kind === "tab" ? row.detail : undefined;
                return (
                  <button
                    key={row.id}
                    id={`${listId}-opt-${index}`}
                    type="button"
                    role="option"
                    aria-selected={isSel}
                    className="nt-omnibar-row"
                    onMouseEnter={() => setSelected(index)}
                    onMouseDown={(event) => {
                      event.preventDefault();
                      commitRow(row, event.altKey || event.metaKey);
                    }}
                  >
                    <span className="nt-omnibar-row-ico" aria-hidden="true">
                      {"icon" in row && row.icon ? (
                        <img className="nt-omnibar-row-favicon" src={row.icon} alt="" width={16} height={16} />
                      ) : (
                        <PixelFittedIcon
                          name={
                            row.kind === "search"
                              ? "browser.omnibox.search"
                              : row.kind === "tab"
                                ? "browser"
                                : "link.web"
                          }
                          size={searchIconSize}
                        />
                      )}
                    </span>
                    <span className="nt-omnibar-row-title">{row.title}</span>
                    {detail && (
                      <>
                        <span className="nt-omnibar-row-sep" aria-hidden="true">
                          -
                        </span>
                        <span className="nt-omnibar-row-detail">{detail}</span>
                      </>
                    )}
                  </button>
                );
              })}
            </div>
          </div>
        )}
      </div>

      <div className="nt-omnibar-trail-group">
        <button
          type="button"
          className="nt-omnibar-tbtn"
          aria-label="Extensions"
          aria-haspopup="menu"
          onMouseDown={(event) => event.preventDefault()}
          onClick={(event) => openToolbarMenu("extensions", event)}
        >
          <PixelFittedIcon name="browser.toolbar.extensions" size={extIconSize} boxSize={buttonBox} />
        </button>
        <button
          type="button"
          className="nt-omnibar-tbtn"
          aria-label={`Profile: ${activeProfile.name}`}
          title={activeProfile.name}
          aria-haspopup="menu"
          onMouseDown={(event) => event.preventDefault()}
          onClick={(event) => openToolbarMenu("profile", event)}
        >
          <span className="nt-omnibar-profile-disc" style={profileStyle} aria-hidden="true">
            {activeMonogram}
          </span>
        </button>
        <button
          type="button"
          className="nt-omnibar-tbtn"
          aria-label="More"
          aria-haspopup="menu"
          onMouseDown={(event) => event.preventDefault()}
          onClick={(event) => openToolbarMenu("more", event)}
        >
          <PixelFittedIcon name="browser.toolbar.more" size={moreIconSize} boxSize={buttonBox} />
        </button>
      </div>
    </header>
  );
}
