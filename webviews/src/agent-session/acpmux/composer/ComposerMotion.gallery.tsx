// l10n-allow-file: gallery fixture and comparison stage text, never shown in the shipped pane.
import React, { useCallback, useLayoutEffect, useRef, useState } from "react";
import { componentEntry } from "../../../gallery/format";
import { MOTION_MS } from "../../../motion/scale.generated";
import { ComposerExpandButton } from "./ComposerExpandButton";
import {
  captureHeroComposerRect,
  clearHeroComposerRect,
  consumeHeroComposerRect,
  playHeroToDockGlide,
} from "./composerHeroBridge";
import {
  composerMotionPolish,
  isHeroDockArm,
  isPillMorphArm,
  type ComposerMotionArm,
} from "./composerMotion.experiment";
import { useComposerPillMorph } from "./useComposerPillMorph";
import "./composerMotion.css";

type StageMode = "empty" | "typing" | "multiline" | "expanded" | "docked";

type VariantCardProps = {
  arm: Exclude<ComposerMotionArm, "off">;
  badge: string;
  title: string;
  subtitle: string;
  initialMode?: StageMode;
  compact?: boolean;
};

const SUGGESTIONS = [
  "Reconcile PR conflicts and verify green CI",
  "Audit composer frame budget at 120 Hz",
  "Compare dark and light glass surfaces",
] as const;

const MODE_TEXT: Record<StageMode, string> = {
  empty: "",
  typing: "Refine the composer spring curve",
  multiline: "Refine the composer spring curve\nTop stays anchored; toolbar glides smoothly down",
  expanded:
    "Refine the composer spring curve\nKeep the top edge anchored and glide the toolbar down\nPreserve zero-lag 120 Hz typing on subsequent lines\nHonor prefers-reduced-motion cleanly",
  docked: "",
};

function PlusGlyph() {
  return (
    <svg
      className="acpmux-icon"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      aria-hidden="true"
    >
      <path d="M8 3.2v9.6M3.2 8h9.6" />
    </svg>
  );
}

function MicGlyph() {
  return (
    <svg
      className="acpmux-icon"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.5"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <rect x="6" y="2.5" width="4" height="7" rx="2" />
      <path d="M3.8 7.8a4.2 4.2 0 0 0 8.4 0M8 12v2" />
    </svg>
  );
}

function ArrowUpGlyph() {
  return (
    <svg
      className="acpmux-icon"
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.6"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M8 12.6V3.4M4.2 7.2 8 3.4l3.8 3.8" />
    </svg>
  );
}

function VariantPreviewCard({ arm, badge, title, subtitle, initialMode = "empty", compact = false }: VariantCardProps) {
  const [mode, setMode] = useState<StageMode>(initialMode);
  const [value, setValue] = useState<string>(MODE_TEXT[initialMode]);
  const [sentPrompt, setSentPrompt] = useState<string | null>(initialMode === "docked" ? MODE_TEXT.typing : null);
  const [boxNode, setBoxNode] = useState<HTMLDivElement | null>(null);
  const dockedBoxRef = useRef<HTMLDivElement | null>(null);

  const pillEnabled = isPillMorphArm(arm);
  const heroEnabled = isHeroDockArm(arm);
  const hasText = /\S/.test(value);
  const isDocked = mode === "docked";

  const pillMorph = useComposerPillMorph({
    enabled: pillEnabled,
    box: isDocked ? dockedBoxRef.current : boxNode,
    value,
    forceCard: mode === "expanded",
  });

  const effectiveMultiline = pillEnabled ? pillMorph.multiline || mode === "multiline" || mode === "expanded" : true;
  const effectiveExpanded = pillEnabled && (pillMorph.expanded || mode === "expanded");

  useLayoutEffect(() => {
    if (!isDocked || !heroEnabled) return;
    const target = dockedBoxRef.current;
    if (!target) return;
    const from = consumeHeroComposerRect();
    if (!from) return;
    return playHeroToDockGlide(target, from);
  }, [isDocked, heroEnabled]);

  const applyMode = useCallback(
    (next: StageMode) => {
      if (next === "docked") {
        if (heroEnabled && boxNode) captureHeroComposerRect(boxNode);
        else clearHeroComposerRect();
        setSentPrompt(value.trim() || MODE_TEXT.typing);
        setValue("");
        setMode("docked");
        return;
      }
      setSentPrompt(null);
      setValue(MODE_TEXT[next]);
      setMode(next);
    },
    [heroEnabled, boxNode, value],
  );

  const composerElement = (
    <div
      ref={isDocked ? dockedBoxRef : setBoxNode}
      className="ui-glass ui-glass-floats nt-composer-surface nt-box"
      data-composer-motion={arm}
      data-composer-multiline={pillEnabled ? (effectiveMultiline ? "true" : "false") : undefined}
      data-composer-expanded={effectiveExpanded ? "true" : undefined}
      data-has-text={hasText ? "true" : undefined}
      style={{
        position: "relative",
        display: "flex",
        flexDirection: "column",
        width: "100%",
        background: "var(--acpmux-composer-solid)",
        boxShadow: "inset 0 0 0 var(--cmux-hairline, 1px) var(--acpmux-composer-edge), var(--elevation-1)",
        borderRadius:
          pillEnabled && !effectiveMultiline
            ? "calc(var(--acpmux-composer-radius) + var(--ds-space-fixed-1))"
            : "var(--acpmux-composer-radius)",
        overflow: "hidden",
      }}
    >
      {pillEnabled && (
        <ComposerExpandButton
          expanded={effectiveExpanded}
          visible={effectiveMultiline}
          onToggle={() => setMode((prev) => (prev === "expanded" ? "multiline" : "expanded"))}
        />
      )}
      <div
        className="nt-input"
        data-split=""
        style={{
          display: "grid",
          gridTemplateColumns:
            pillEnabled && !effectiveMultiline
              ? "max-content minmax(0, 1fr) max-content max-content"
              : "max-content minmax(0, 1fr) max-content",
          gridTemplateRows: pillEnabled && !effectiveMultiline ? "minmax(52px, auto)" : "auto 42px",
          gridTemplateAreas:
            pillEnabled && !effectiveMultiline ? '"plus field chips pick"' : '"field field field" "plus chips pick"',
          alignItems: pillEnabled && !effectiveMultiline ? "center" : "stretch",
          width: "100%",
          boxSizing: "border-box",
          columnGap:
            compact && pillEnabled && !effectiveMultiline ? "var(--ds-space-fixed-1)" : "var(--ds-space-fixed-2)",
          paddingInline:
            pillEnabled && !effectiveMultiline
              ? compact
                ? "var(--ds-space-fixed-2)"
                : "var(--ds-space-fixed-3)"
              : "0px",
        }}
      >
        <div
          className="nt-field-slot"
          style={{
            gridArea: "field",
            minWidth: 0,
            boxSizing: "border-box",
            padding:
              pillEnabled && !effectiveMultiline
                ? "var(--ds-space-fixed-3) 0px"
                : "var(--ds-space-fixed-3) var(--ds-space-fixed-4) var(--ds-space-fixed-2)",
            paddingInlineEnd:
              pillEnabled && effectiveMultiline
                ? "calc(var(--ds-space-fixed-4) + var(--ds-control-compact))"
                : undefined,
            minHeight: effectiveExpanded ? "128px" : undefined,
          }}
        >
          <textarea
            aria-label={`${title} prompt`}
            className="nt-field acpmux-md-field"
            cols={1}
            rows={effectiveExpanded ? 5 : effectiveMultiline ? 2 : 1}
            value={value}
            placeholder={isDocked ? "Follow up…" : "Where should we begin?"}
            onChange={(event) => {
              const next = event.target.value;
              setValue(next);
              if (!/\S/.test(next) && !next.includes("\n")) setMode("empty");
              else if (next.includes("\n")) setMode((prev) => (prev === "expanded" ? "expanded" : "multiline"));
              else setMode("typing");
            }}
            style={{
              width: "100%",
              maxWidth: "100%",
              minWidth: 0,
              fieldSizing: "fixed",
              boxSizing: "border-box",
              border: 0,
              outline: "none",
              resize: "none",
              background: "transparent",
              color: "var(--agent-text)",
              font: "inherit",
              fontSize: "var(--text-content)",
              lineHeight: "var(--text-content--line-height)",
              padding: 0,
              margin: 0,
            }}
          />
        </div>

        <div
          className="acpmux-picker nt-split-plus"
          style={{
            gridArea: "plus",
            alignSelf: "center",
            marginInlineStart: pillEnabled && !effectiveMultiline ? "0px" : "var(--ds-space-fixed-3)",
          }}
        >
          <button
            type="button"
            className="acpmux-picker-button"
            aria-label="Attach"
            style={{
              display: "inline-flex",
              alignItems: "center",
              justifyContent: "center",
              width: "var(--ds-control-row)",
              height: "var(--ds-control-row)",
              border: 0,
              borderRadius: "50%",
              background: "transparent",
              color: "var(--agent-muted)",
            }}
          >
            <PlusGlyph />
          </button>
        </div>

        <div
          className="nt-foot"
          style={{
            gridArea: "chips",
            display: "flex",
            alignItems: "center",
            alignSelf: "center",
            gap: "var(--ds-space-fixed-2)",
            minWidth: 0,
            overflow: "hidden",
          }}
        >
          <span
            style={{
              fontSize: "var(--text-detail)",
              color: "var(--agent-muted)",
              whiteSpace: "nowrap",
              overflow: "hidden",
              textOverflow: "ellipsis",
              minWidth: 0,
              maxWidth: "100%",
              marginInlineStart: "0px",
            }}
          >
            {compact && pillEnabled && !effectiveMultiline ? "Opus" : "Opus · Medium"}
          </span>
        </div>

        <div
          className="nt-pickers"
          style={{
            gridArea: "pick",
            display: "flex",
            alignItems: "center",
            gap: "var(--ds-space-fixed-1)",
            marginInlineEnd: pillEnabled && !effectiveMultiline ? "0px" : "var(--ds-space-fixed-3)",
            padding: 0,
            flexShrink: 0,
            minHeight: "var(--ds-control-row)",
          }}
        >
          <button
            type="button"
            className="acpmux-mic"
            aria-label="Voice input"
            style={{
              display: "inline-flex",
              alignItems: "center",
              justifyContent: "center",
              width: "var(--ds-control-row)",
              height: "var(--ds-control-row)",
              border: 0,
              borderRadius: "50%",
              background: "transparent",
              color: "var(--agent-muted)",
            }}
          >
            <MicGlyph />
          </button>
          <button
            type="button"
            className={`acpmux-send${hasText ? " acpmux-send-ready" : ""}`}
            aria-label="Send"
            onClick={() => applyMode("docked")}
            style={{
              display: "inline-flex",
              alignItems: "center",
              justifyContent: "center",
              width: "var(--ds-control-row)",
              height: "var(--ds-control-row)",
              border: 0,
              borderRadius: "50%",
              background: hasText ? "var(--agent-accent)" : "var(--ds-surface-hover)",
              color: hasText ? "var(--agent-accent-text, Canvas)" : "var(--agent-muted)",
            }}
          >
            <ArrowUpGlyph />
          </button>
        </div>
      </div>
    </div>
  );

  return (
    <article
      className="acpmux-shell"
      data-composer-motion={arm}
      style={{
        display: "flex",
        flexDirection: "column",
        gap: "var(--ds-space-3)",
        padding: compact ? "var(--ds-space-3)" : "var(--ds-space-4)",
        borderRadius: "var(--ds-radius-card)",
        background: "var(--cmux-surface-solid)",
        boxShadow: "inset 0 0 0 var(--cmux-hairline, 1px) var(--acpmux-composer-edge)",
        minWidth: 0,
      }}
    >
      <header style={{ display: "flex", flexDirection: "column", gap: "var(--ds-space-1)" }}>
        <div
          style={{
            display: "flex",
            alignItems: "center",
            justifyContent: "space-between",
            flexWrap: "wrap",
            gap: "var(--ds-space-2)",
          }}
        >
          <span
            style={{
              fontSize: "var(--text-caption)",
              fontWeight: 600,
              color: "var(--agent-accent)",
            }}
          >
            {badge}
          </span>
          <span style={{ fontSize: "var(--text-caption)", color: "var(--agent-muted)" }}>
            {isDocked
              ? "Docked Chat"
              : effectiveExpanded
                ? "Expanded"
                : effectiveMultiline
                  ? "Multi-line Card"
                  : "Single-line Pill"}
          </span>
        </div>
        <div style={{ fontSize: "var(--text-title)", fontWeight: 600, color: "var(--agent-text)" }}>{title}</div>
        <div style={{ fontSize: "var(--text-detail)", color: "var(--agent-muted)" }}>{subtitle}</div>
      </header>

      <div
        className="nt-screen"
        data-composer-motion={arm}
        data-composer-has-text={hasText ? "true" : undefined}
        style={{
          display: "flex",
          flexDirection: "column",
          justifyContent: isDocked ? "space-between" : "flex-start",
          minHeight: compact ? "220px" : "300px",
          padding: compact ? "var(--ds-space-3)" : "var(--ds-space-4)",
          minWidth: 0,
          borderRadius: "var(--ds-radius-card)",
          background: "var(--acpmux-base, var(--cmux-surface-solid))",
          boxShadow: "inset 0 0 0 var(--cmux-hairline, 1px) var(--acpmux-composer-edge)",
          gap: "var(--ds-space-3)",
        }}
      >
        {isDocked ? (
          <>
            <div style={{ display: "flex", flexDirection: "column", gap: "var(--ds-space-2)" }}>
              <div
                style={{
                  alignSelf: "flex-end",
                  maxWidth: "85%",
                  padding: "var(--ds-space-2) var(--ds-space-3)",
                  borderRadius: "var(--ds-radius-card)",
                  background: "var(--ds-surface-hover)",
                  color: "var(--agent-text)",
                  fontSize: "var(--text-body)",
                }}
              >
                {sentPrompt}
              </div>
              <div style={{ fontSize: "var(--text-detail)", color: "var(--agent-muted)" }}>
                {heroEnabled
                  ? "Hero composer glided continuously down into the chat dock (220 ms spring)."
                  : "Chat mounted docked composer directly."}
              </div>
            </div>
            <div className="acpmux-composer" data-composer-look="codex" data-composer-grid="" style={{ width: "100%" }}>
              {composerElement}
            </div>
          </>
        ) : (
          <>
            <div
              style={{
                textAlign: "center",
                fontSize: compact ? "var(--text-title)" : "var(--text-heading)",
                fontWeight: 600,
                color: "var(--agent-text)",
                paddingTop: compact ? "var(--ds-space-2)" : "var(--ds-space-4)",
              }}
            >
              Where should we begin?
            </div>
            <div className="nt-composer" data-composer-motion={arm}>
              {composerElement}
            </div>
            <div
              className="nt-chats"
              style={{
                marginTop: "var(--ds-space-1)",
                display: "flex",
                flexDirection: "column",
                gap: "var(--ds-space-2)",
              }}
            >
              {SUGGESTIONS.map((item) => (
                <div
                  key={item}
                  style={{
                    fontSize: "var(--text-detail)",
                    color: "var(--agent-muted)",
                    padding: "var(--ds-space-1) var(--ds-space-2)",
                    borderRadius: "var(--ds-radius-control)",
                    background: "var(--ds-surface-card)",
                  }}
                >
                  {item}
                </div>
              ))}
            </div>
          </>
        )}
      </div>

      <div style={{ display: "flex", flexWrap: "wrap", gap: "var(--ds-space-1)" }}>
        {(
          [
            ["empty", "Empty"],
            ["typing", "Type"],
            ["multiline", "Shift+Enter"],
            ["expanded", "Expand ⤢"],
            ["docked", "Send → Dock"],
          ] as const
        ).map(([target, label]) => (
          <button
            key={target}
            type="button"
            onClick={() => applyMode(target)}
            style={{
              height: "var(--ds-control-compact)",
              padding: "0 var(--ds-space-2)",
              border: 0,
              borderRadius: "var(--ds-radius-control)",
              background: mode === target ? "var(--agent-accent)" : "var(--ds-surface-hover)",
              color: mode === target ? "var(--agent-accent-text, Canvas)" : "var(--agent-text)",
              fontSize: "var(--text-caption)",
              fontWeight: 600,
            }}
          >
            {label}
          </button>
        ))}
      </div>
    </article>
  );
}

type GalleryProps = {
  view: "side-by-side" | "variant-a" | "variant-b" | "variant-c" | "filmstrip";
};

function ComposerMotionGallery({ view }: GalleryProps) {
  if (view === "variant-a") {
    return (
      <div style={{ padding: "var(--ds-space-4)", maxWidth: "680px", marginInline: "auto" }}>
        <VariantPreviewCard
          arm="crisp-spring"
          badge="VARIANT A · CRISP SPRING"
          title={`Crisp Spring (${MOTION_MS.standard} ms)`}
          subtitle="Keeps the 2-row Unified Card layout; upgrades height settle, Send morph, and New Tab suggestions fade."
        />
      </div>
    );
  }
  if (view === "variant-b") {
    return (
      <div style={{ padding: "var(--ds-space-4)", maxWidth: "680px", marginInline: "auto" }}>
        <VariantPreviewCard
          arm="pill-morph"
          badge="VARIANT B · PILL-TO-CARD MORPH"
          title="Pill-to-Card Morph (220 ms)"
          subtitle="Compact single-line pill that FLIP-morphs into a multi-line card with gliding toolbar and ⤢ expand toggle."
        />
      </div>
    );
  }
  if (view === "variant-c") {
    return (
      <div style={{ padding: "var(--ds-space-4)", maxWidth: "680px", marginInline: "auto" }}>
        <VariantPreviewCard
          arm="hero-dock"
          badge="VARIANT C · HERO-TO-DOCK + PILL MORPH"
          title="Continuous Hero-to-Dock + Pill Morph"
          subtitle="Variant B's pill-to-card morph plus a shared-element FLIP glide on New Tab → Chat submit."
        />
      </div>
    );
  }
  if (view === "filmstrip") {
    return (
      <div
        style={{
          display: "grid",
          gridTemplateColumns: "repeat(auto-fit, minmax(min(100%, 340px), 1fr))",
          gap: "var(--ds-space-4)",
          padding: "var(--ds-space-4)",
          width: "1040px",
          maxWidth: "100%",
          boxSizing: "border-box",
          marginInline: "auto",
        }}
      >
        <VariantPreviewCard
          arm="pill-morph"
          badge="STEP 1 · EMPTY PILL"
          title="Compact 52 px Pill"
          subtitle="Single row, suggestions visible"
          initialMode="empty"
          compact
        />
        <VariantPreviewCard
          arm="pill-morph"
          badge="STEP 2 · TYPING"
          title="Send Ready + Fade"
          subtitle="Accent Send pops; suggestions dim"
          initialMode="typing"
          compact
        />
        <VariantPreviewCard
          arm="pill-morph"
          badge="STEP 3 · SHIFT+ENTER"
          title="Multi-line Card + ⤢"
          subtitle="Toolbar glided down; ⤢ faded in"
          initialMode="multiline"
          compact
        />
        <VariantPreviewCard
          arm="hero-dock"
          badge="STEP 4 · SUBMIT"
          title="Hero → Dock Glide"
          subtitle="Shared-element glide into chat dock"
          initialMode="docked"
          compact
        />
      </div>
    );
  }

  return (
    <div
      style={{
        display: "grid",
        gridTemplateColumns: "repeat(auto-fit, minmax(min(100%, 340px), 1fr))",
        gap: "var(--ds-space-4)",
        padding: "var(--ds-space-4)",
        width: "1248px",
        maxWidth: "100%",
        boxSizing: "border-box",
        marginInline: "auto",
      }}
    >
      <VariantPreviewCard
        arm="crisp-spring"
        badge="VARIANT A"
        title="Crisp Spring"
        subtitle={`${MOTION_MS.standard} ms settle, Send morph, suggestions fade, zero layout shift.`}
        initialMode="empty"
        compact
      />
      <VariantPreviewCard
        arm="pill-morph"
        badge="VARIANT B"
        title="Pill-to-Card Morph"
        subtitle="52 px pill → multi-line card FLIP morph + gliding bar + ⤢."
        initialMode="empty"
        compact
      />
      <VariantPreviewCard
        arm="hero-dock"
        badge="VARIANT C"
        title="Hero-to-Dock + Pill Morph"
        subtitle="Variant B + continuous shared-element New Tab → Chat glide."
        initialMode="empty"
        compact
      />
    </div>
  );
}

export default componentEntry<GalleryProps>({
  id: "agent-pane.composer-motion",
  title: "Composer motion polish variants (A / B / C)",
  area: "Agent pane",
  height: 540,
  widths: { narrow: 680, normal: 1120, wide: 1360 },
  covers: [
    "agent-session/acpmux/composer/composerMotion.css",
    "agent-session/acpmux/composer/useComposerPillMorph.ts",
    "agent-session/acpmux/composer/composerHeroBridge.ts",
    "agent-session/acpmux/composer/ComposerExpandButton.tsx",
  ],
  keywords: ["composer", "motion", "animation", "pill", "morph", "spring", "hero", "dock"],
  load: async () => ComposerMotionGallery,
  pane: true,
  styles: () =>
    Promise.all([
      import("../styles.css"),
      import("../composerLook.css"),
      import("../composerStates.css"),
      import("../composerControls.css"),
      import("./composerMotion.css"),
    ]),
  variants: {
    "side-by-side": {
      props: { view: "side-by-side" },
      note: "All three variants side by side (Variant A Crisp Spring, Variant B Pill-to-Card Morph, Variant C Hero-to-Dock).",
    },
    "filmstrip-states": {
      props: { view: "filmstrip" },
      height: 920,
      note: "Four-stage visual filmstrip: Empty Pill → Typing → Multi-line Card + ⤢ → Hero-to-Dock Submit.",
    },
    "variant-a-crisp-spring": {
      props: { view: "variant-a" },
      note: `Variant A: Crisp Spring (${MOTION_MS.standard} ms critically damped settle, Send ready morph, suggestions fade).`,
    },
    "variant-b-pill-morph": {
      props: { view: "variant-b" },
      note: "Variant B: Pill-to-Card Morph (ChatGPT-inspired compact pill expanding smoothly into multi-line card).",
    },
    "variant-c-hero-dock": {
      props: { view: "variant-c" },
      note: "Variant C: Continuous Hero-to-Dock glide + Pill-to-Card Morph.",
    },
  },
  experiment: {
    definition: composerMotionPolish,
    script: [
      {
        name: "Expand to multi-line",
        run: async (ctx) => {
          await ctx.click({ text: "Shift+Enter" });
        },
      },
      {
        name: "Send to chat dock",
        run: async (ctx) => {
          await ctx.click({ text: "Send → Dock" });
        },
      },
    ],
  },
});
