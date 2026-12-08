import { EditDiff } from "../conversation/EditDiff";
import type { TurnFile } from "../diff";

/** Both approval surfaces show the request's edits whole, before the person answers, in the ask
 *  card's well (permissions/AskCard.tsx), which scrolls them, so a long diff never pushes the answer
 *  buttons out of view. One file is drawn `headless`: the card's header names it and its counts
 *  (Unified C2: the name once). Several files keep each file's own header. */
export function ProposedEdits({ files }: { files: readonly TurnFile[] }) {
  if (!files.length) return null;
  const single = files.length === 1;
  return (
    <div className="acpmux-permission-edits">
      {files.map((file) => (
        <EditDiff key={file.path} file={file} whole headless={single} />
      ))}
    </div>
  );
}
