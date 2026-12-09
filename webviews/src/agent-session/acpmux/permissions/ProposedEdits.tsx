import { EditDiff } from "../conversation/EditDiff";
import type { TurnFile } from "../diff";

/** Both approval surfaces show the request's edits whole, before the person answers, in the ask
 *  card's well (permissions/AskCard.tsx), which scrolls them, so a long diff never pushes the answer
 *  buttons out of view. When the card header already names the single file and its counts, pass
 *  `headless` so `EditDiff` omits its duplicate header. */
export function ProposedEdits({ files, headless = false }: { files: readonly TurnFile[]; headless?: boolean }) {
  if (!files.length) return null;
  const singleHeadless = headless && files.length === 1;
  return (
    <div className="acpmux-permission-edits">
      {files.map((file) => (
        <EditDiff key={file.path} file={file} whole headless={singleHeadless} />
      ))}
    </div>
  );
}
