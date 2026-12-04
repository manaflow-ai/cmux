// First: the React commit hook for `cmux app chat perf`'s rerender counts must exist before react-dom loads.
import "./renderHook";
import { installBrowserHost } from "./browser/host";
import { installHiddenRebuild } from "./hiddenRebuild";
import { mountAcpmux } from "./mountModel";
import { installPhoneHost } from "./phoneHost";

installBrowserHost();
// The iPhone app's host (phoneHost.ts): only on a page the app marked; before the pane mounts.
installPhoneHost();
mountAcpmux();
// HIDDEN-REBUILD: a hidden chat page that grew live rebuilds its document (hiddenRebuild.ts).
installHiddenRebuild();
