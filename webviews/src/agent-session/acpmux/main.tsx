// First: the React commit hook for `cmux app chat perf`'s rerender counts must exist before react-dom loads.
import "./renderHook";
import { installBrowserHost } from "./browser/host";
import { installHiddenRebuild } from "./hiddenRebuild";
import { mountAcpmux } from "./mountModel";

installBrowserHost();
mountAcpmux();
// HIDDEN-REBUILD: a hidden chat page that grew live rebuilds its document (hiddenRebuild.ts).
installHiddenRebuild();
