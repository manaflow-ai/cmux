import { useT } from "../i18n";
import { callChipHost } from "../chips/host";
import { isMarkdownPath } from "./writtenArtifactsModel";
import { Tooltip } from "../../../ui/Tooltip";
import { Button } from "../../../ui/Button";

/// Open on a Markdown file the agent wrote or changed, in the edited-files card's own place for that
/// file (one per file, however often the turn wrote it): the file in cmux's Markdown page beside the
/// chat, through the path chip's open (`link.openPath`: the deny list, the chat's folders, a user
/// gesture; a Cloud chat's file opens on its machine). The page reads the path, not the text a call
/// recorded, and follows the file as it changes, so a later write updates that same page
/// (docs/design/next-rich-output.md: no chip of its own in the chat). Nothing for any other file.
export function OpenWrittenMarkdown({ path }: { path: string }) {
  const t = useT();
  if (!isMarkdownPath(path)) return null;
  const name = path.split("/").pop() ?? path;
  return (
    <Tooltip label={path}>
      <Button
        bare
        type="button"
        className="acpmux-review-changes acpmux-edited-open"
        aria-label={`${t("artifact.open")} · ${name}`}
        onClick={() => void callChipHost("link.openPath", { path })}
      >
        {t("artifact.open")}
      </Button>
    </Tooltip>
  );
}
