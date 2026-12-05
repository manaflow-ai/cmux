import { Tooltip } from "../../ui/Tooltip";

// The composer's status line row (the hook that asks for it: useComposerStatusLine.ts).

/// The line, one muted row under the composer on the quiet row's column, cut with an ellipsis
/// past the pane's width (its whole text in the tooltip).
export function ComposerStatusLine({ line }: { line: string }) {
  return (
    <Tooltip label={line}>
      <div className="acpmux-composer-status-line" data-composer-status-line="">
        {line}
      </div>
    </Tooltip>
  );
}
