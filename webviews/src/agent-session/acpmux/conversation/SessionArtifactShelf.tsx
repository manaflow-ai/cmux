// Session Artifact Shelf: lists every artifact created by the current session and its subagents
// so deliverables are never lost in transcript scrollback or `/tmp`. Clicking a row opens it
// directly in ArtifactPanel (design/menus.md: no redundant Open button on clickable rows).
import { useContext, useMemo, useState } from "react";
import { useTranscriptRows } from "../pane/rowsStore";
import { outputArtifacts } from "../session-info/outputsSectionModel";
import { ArtifactContext } from "./artifactPreview";
import { useScrollEdges } from "../../../ui/scrollEdges";
import { useT } from "../i18n";
import type { OutputArtifact } from "../session-info/outputsSectionModel";
import { documentName, type Artifact } from "./artifactPreview";
import { Close, CodeBrackets, FileDoc, ImageIcon, Pin } from "./icons";

export type ShelfArtifactKindFilter = "all" | "markdown" | "html" | "svg";

export type ShelfArtifactItem = {
  readonly key: string;
  readonly title: string;
  readonly artifact: Artifact;
  readonly versionCount: number;
  readonly fromSubagent?: boolean;
  readonly subagentLabel?: string;
  readonly pinned?: boolean;
};

/** Build shelf entries from the session's projected outputs and optional subagent outputs. */
export function buildShelfArtifacts(
  outputs: readonly OutputArtifact[],
  versionCounts?: ReadonlyMap<string, number>,
  extra: readonly ShelfArtifactItem[] = [],
): ShelfArtifactItem[] {
  const seen = new Set<string>();
  const items: ShelfArtifactItem[] = [];
  for (const out of outputs) {
    const title =
      out.title ||
      documentName(out.artifact) ||
      out.artifact.path?.split(/[\\/]/).pop() ||
      out.artifact.lang.toUpperCase();
    seen.add(out.key);
    items.push({
      key: out.key,
      title,
      artifact: out.artifact,
      versionCount: Math.max(1, versionCounts?.get(out.key) ?? 1),
    });
  }
  for (const item of extra) {
    if (seen.has(item.key)) continue;
    seen.add(item.key);
    items.push(item);
  }
  return items;
}

function kindLabel(artifact: Artifact): string {
  if (/^(jsx|tsx)$/i.test(artifact.lang)) return "React";
  if (artifact.kind === "html") return "HTML";
  if (artifact.kind === "svg") return "SVG";
  return "Markdown";
}

function ShelfKindIcon({ artifact }: { artifact: Artifact }) {
  if (artifact.kind === "svg") return <ImageIcon size={14} />;
  if (artifact.kind === "html") return <CodeBrackets size={14} />;
  return <FileDoc size={14} />;
}

export function SessionArtifactShelf({
  items,
  activeKey,
  onSelect,
  onClose,
}: {
  items: readonly ShelfArtifactItem[];
  activeKey?: string;
  onSelect(item: ShelfArtifactItem): void;
  onClose(): void;
}) {
  const t = useT();
  const [query, setQuery] = useState("");
  const [kindFilter, setKindFilter] = useState<ShelfArtifactKindFilter>("all");
  const scrollEdges = useScrollEdges();

  const filtered = useMemo(() => {
    const needle = query.trim().toLowerCase();
    return items.filter((item) => {
      if (kindFilter !== "all" && item.artifact.kind !== kindFilter) return false;
      if (!needle) return true;
      return (
        item.title.toLowerCase().includes(needle) ||
        (item.artifact.path?.toLowerCase().includes(needle) ?? false) ||
        (item.subagentLabel?.toLowerCase().includes(needle) ?? false) ||
        kindLabel(item.artifact).toLowerCase().includes(needle)
      );
    });
  }, [items, kindFilter, query]);

  const counts = useMemo(() => {
    const map: Record<ShelfArtifactKindFilter, number> = { all: items.length, markdown: 0, html: 0, svg: 0 };
    for (const item of items) map[item.artifact.kind] += 1;
    return map;
  }, [items]);

  return (
    // oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- Escape closes the shelf drawer.
    <section
      className="acpmux-artifact-shelf"
      aria-label={t("artifact.shelf.title")}
      // ui-allow: Escape closes the shelf drawer
      onKeyDown={(event) => {
        if (event.key !== "Escape" || event.defaultPrevented) return;
        event.preventDefault();
        onClose();
      }}
    >
      <header className="acpmux-artifact-shelf__header">
        <span className="acpmux-artifact-shelf__title">{t("artifact.shelf.title")}</span>
        <span className="acpmux-artifact-shelf__count">{items.length}</span>
        <button
          type="button"
          className="cv-iconbtn cv-iconbtn--compact"
          aria-label={t("artifact.close")}
          onClick={onClose}
        >
          <Close size={14} />
        </button>
      </header>
      <div className="acpmux-artifact-shelf__controls">
        <input
          type="search"
          className="acpmux-artifact-shelf__search"
          value={query}
          placeholder={t("artifact.shelf.search")}
          aria-label={t("artifact.shelf.search")}
          onChange={(event) => setQuery(event.target.value)}
        />
        <div className="acpmux-artifact-shelf__filters">
          {(["all", "markdown", "html", "svg"] as const).map((filter) => {
            if (filter !== "all" && counts[filter] === 0) return null;
            const label =
              filter === "all"
                ? t("artifact.shelf.all")
                : filter === "markdown"
                  ? "Markdown"
                  : filter === "html"
                    ? "HTML / React"
                    : "SVG";
            return (
              <button
                key={filter}
                type="button"
                className="acpmux-artifact-shelf__chip"
                aria-pressed={kindFilter === filter}
                onClick={() => setKindFilter(filter)}
              >
                {label}
              </button>
            );
          })}
        </div>
      </div>
      <div ref={scrollEdges} className="acpmux-artifact-shelf__list ui-scroll-edge-fade">
        {filtered.length === 0 ? (
          <p className="acpmux-artifact-shelf__empty">{t("artifact.shelf.empty")}</p>
        ) : (
          filtered.map((item) => {
            const active = activeKey === item.key;
            return (
              <button
                key={item.key}
                type="button"
                className="acpmux-artifact-shelf__row"
                data-active={active || undefined}
                onClick={() => onSelect(item)}
              >
                <span className="acpmux-artifact-shelf__icon" aria-hidden="true">
                  <ShelfKindIcon artifact={item.artifact} />
                </span>
                <span className="acpmux-artifact-shelf__meta">
                  <span className="acpmux-artifact-shelf__row-title">{item.title}</span>
                  {(item.artifact.path || item.fromSubagent) && (
                    <span className="acpmux-artifact-shelf__row-sub">
                      {item.fromSubagent ? item.subagentLabel || t("artifact.shelf.subagent") : item.artifact.path}
                    </span>
                  )}
                </span>
                <span className="acpmux-artifact-shelf__badges">
                  {item.pinned && <Pin filled size={12} />}
                  <span className="acpmux-artifact-shelf__badge">{`v${item.versionCount}`}</span>
                  <span className="acpmux-artifact-shelf__kind">{kindLabel(item.artifact)}</span>
                </span>
              </button>
            );
          })
        )}
      </div>
    </section>
  );
}

/**
 * Compact session-level trigger + expandable shelf drawer mounted in the chat pane.
 * Subscribes via `useRowsValue` + WeakMap-cached `outputArtifacts` so unrelated streaming tokens
 * cause zero extra work, and renders nothing when the session has no artifacts yet.
 */
export function SessionArtifactShelfStrip({
  activeKey,
  onOpen,
}: {
  activeKey?: string;
  onOpen?: (artifact: Artifact) => void;
}) {
  const t = useT();
  const contextOpen = useContext(ArtifactContext);
  const openArtifact = onOpen ?? contextOpen;
  const [open, setOpen] = useState(false);
  const rows = useTranscriptRows();
  const outputs = useMemo(() => outputArtifacts(rows), [rows]);
  const items = useMemo(() => buildShelfArtifacts(outputs), [outputs]);

  if (items.length === 0 || !openArtifact) return null;

  return (
    <div className="acpmux-artifact-shelf-strip">
      <div className="acpmux-artifact-shelf-strip__bar">
        <button
          type="button"
          className="acpmux-artifact-shelf-trigger"
          aria-expanded={open}
          aria-pressed={open}
          onClick={() => setOpen((was) => !was)}
        >
          <FileDoc size={13} />
          <span>{t("artifact.shelf.open")}</span>
          <span>{`(${items.length})`}</span>
        </button>
      </div>
      {open && (
        <SessionArtifactShelf
          items={items}
          activeKey={activeKey}
          onSelect={(item) => {
            openArtifact(item.artifact);
            setOpen(false);
          }}
          onClose={() => setOpen(false)}
        />
      )}
    </div>
  );
}
