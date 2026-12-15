// First: the React commit hook for `cmux app chat perf`'s rerender counts must exist before react-dom loads.
import "./renderHook";
import { installBrowserHost } from "./browser/host";
import { installHiddenRebuild } from "./hiddenRebuild";
import { mountAcpmux } from "./mountModel";
import { bootAgentTheme } from "./bootTheme";
import { applyPaneTheme } from "./paneTheme";

// The pane's theme as the host set it at document start (bootTheme.ts), before the first render: the composer and
// the transcript draw in it from their first frame, not on the stylesheet's fallbacks until the theme event comes.
const bootTheme = bootAgentTheme();
if (bootTheme) applyPaneTheme(bootTheme as Record<string, unknown>);
installBrowserHost();
mountAcpmux();
// HIDDEN-REBUILD: a hidden chat page that grew live rebuilds its document (hiddenRebuild.ts).
installHiddenRebuild();
