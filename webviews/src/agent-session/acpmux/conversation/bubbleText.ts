// The words a sent prompt's bubble shows: what the person wrote, without what went to the agent only.
import { withoutAnnotationsBlock } from "../annotations/annotationModel";
import { withoutAttachedFileNotes } from "../attachments";
import { frameTextOf, rowImageNames, withoutFramesNotes } from "../composer/videoPrompt";
import type { AcpmuxRow } from "../model";
import { tourBubbleText } from "../repoTour/tourModel";
import { withoutSkillDollars, type SkillCatalog } from "../slashCommands";

export const bubbleText = (row: AcpmuxRow, text: string, skills: SkillCatalog): string =>
  // A repo tour's prompt reads as its first line; the rest is agent instructions (repoTour/).
  tourBubbleText(text) ??
  withoutSkillDollars(
    withoutAttachedFileNotes(
      withoutFramesNotes(withoutAnnotationsBlock(text), frameTextOf(rowImageNames(row)), !row.pasted?.length),
    ),
    skills,
  );
