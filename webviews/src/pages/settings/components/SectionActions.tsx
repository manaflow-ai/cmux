// The registry buttons at the end of a section (Welcome Checklist, Make Default Terminal, Import
// from Browser, Reload Configuration, ...), as the Swift window showed them. The app gives their
// titles and availability; a press runs the action (cmux.app.action.run).
import { Button } from "../../../ui/Button";
import { useQuery } from "@tanstack/react-query";
import { useStore } from "../context";
import { sectionActionsQuery } from "../sectionQueries";
import { useSeveralSpaces } from "../cardRows";

const NONE: never[] = [];

/** The section's buttons, from the query its route's loader (or a hover on its link) filled. */
export function SectionActions({ section }: { section: string }) {
  const store = useStore();
  const all = useQuery(sectionActionsQuery(store, section)).data ?? NONE;
  // With one space no button names spaces (New Space, Set Space Theme…); the palette still has them.
  // Settings > Keyboard keeps only Open Keyboard Shortcuts (Search Keyboard Shortcuts stays in the palette/Help menu).
  const severalSpaces = useSeveralSpaces();
  const actions = all.filter(
    (action) =>
      (severalSpaces || !action.id.startsWith("space.")) &&
      !(section === "keyboard" && action.id === "palette.searchShortcuts"),
  );
  return (
    <div data-section-actions={section}>
      {actions.length > 0 && (
        <section className="group">
          <div className="section-actions">
            {actions.map((action) => (
              <Button
                type="button"
                key={action.id}
                className="button"
                data-action={action.id}
                disabled={!action.enabled}
                title={action.hint ?? undefined}
                onClick={() => store.runSectionAction(action.id)}
              >
                {action.title}
              </Button>
            ))}
          </div>
        </section>
      )}
    </div>
  );
}
