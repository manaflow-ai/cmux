// A reply's Markdown table, with Open and Copy on its own top-right corner on hover or keyboard
// focus. Copy puts the Markdown, TSV and an HTML table on the clipboard, so it pastes into Sheets,
// Numbers or Notes as cells (tableFormats.ts); Open shows the table in the side panel.
//
// The table fits the column: its columns share the width by how much text each holds, and a
// cell's text wraps at word ends. Only a table whose unbreakable words cannot fit (a long path, a
// hash) scrolls sideways, in its own box, with the transcript's thin thumb and a fade at the edge
// while more lies past it (sideways.ts), never a word cut at the edge (Leo 2026-11-05, on a status
// table clipped mid-word with its actions far off to the right).
import { memo, useContext, type ReactNode } from "react";
import { experimentArm } from "../../../experiments/experiment";
import { rowIconSize } from "../icons/iconSize";
import { useT } from "../i18n";
import { ArtifactContext, InArtifactPanel } from "./artifactPreview";
import { SIDEWAYS_SCROLLER, useSidewaysRef } from "./blockPartsModel";
import { copyTextResult } from "./clipboard";
import { CopyButton } from "./CopyButton";
import { Expand } from "./icons";
import { tableActionsPlace } from "./tableActions.experiment";
import { copyTable, hasHeader, tableMarkdown, type Table } from "./tableFormats";

const TABLE_ACTION_ICON_SIZE = rowIconSize(12);

export function TableBlock({
  table,
  cell,
  className = "",
}: {
  table: Table;
  /** Draws a cell's inline Markdown (Markdown.tsx renderInline). */
  cell: (text: string) => ReactNode;
  className?: string;
}) {
  const t = useT();
  // In the side panel the table is already open: no Open into the panel that shows it.
  const openInPanel = useContext(ArtifactContext);
  const open = useContext(InArtifactPanel) ? undefined : openInPanel;
  const wrap = useSidewaysRef<HTMLDivElement>();
  const place = experimentArm(tableActionsPlace);
  // No empty header row: a table whose header is all blank draws its rows only. One with an empty
  // top-left corner labels its rows with its first column.
  const header = hasHeader(table);
  const labeled = header && !table.header[0]?.trim();
  const markdown = tableMarkdown(table);
  return (
    <div className={`cv-table-block${className}`} data-actions={place}>
      {/* Bare buttons on its corner, as a code card's (cornerActions.ts); only `above`, which sits
          over the line before the table, keeps the glass pill under them. */}
      <div className={`cv-table-tools${place === "above" ? " ui-glass" : ""}`}>
        {open && (
          <button
            type="button"
            className="cv-iconbtn cv-iconbtn--compact"
            aria-label={t("table.open")}
            title={t("table.open")}
            onClick={() => open({ kind: "markdown", lang: "markdown", code: markdown, table: true })}
          >
            <Expand size={TABLE_ACTION_ICON_SIZE} />
          </button>
        )}
        <CopyButton
          text={markdown}
          label={t("table.copy")}
          className="cv-iconbtn cv-iconbtn--compact"
          size={TABLE_ACTION_ICON_SIZE}
          copy={() => copyTable(table, copyTextResult)}
        />
      </div>
      <div className="cv-table-wrap" ref={wrap} {...SIDEWAYS_SCROLLER}>
        <table className={`cv-table${labeled ? " cv-table--labeled" : ""}`} data-headless={header ? undefined : ""}>
          {header && (
            <thead>
              <TableHeaderRow header={table.header} align={table.align} cell={cell} />
            </thead>
          )}
          <tbody>
            {table.rows.map((row, ri) => (
              <TableBodyRow key={ri} row={row} align={table.align} cell={cell} />
            ))}
          </tbody>
        </table>
      </div>
    </div>
  );
}

const TableHeaderRow = memo(function TableHeaderRow({
  header,
  align,
  cell,
}: {
  header: readonly string[];
  align: Table["align"];
  cell: (text: string) => ReactNode;
}) {
  return (
    <tr>
      {header.map((text, i) => (
        <th key={i} style={{ textAlign: align[i] ?? "left" }}>
          {cell(text)}
        </th>
      ))}
    </tr>
  );
});

const TableBodyRow = memo(function TableBodyRow({
  row,
  align,
  cell,
}: {
  row: readonly string[];
  align: Table["align"];
  cell: (text: string) => ReactNode;
}) {
  return (
    <tr>
      {row.map((text, i) => (
        <td key={i} style={{ textAlign: align[i] ?? "left" }}>
          {cell(text)}
        </td>
      ))}
    </tr>
  );
});
