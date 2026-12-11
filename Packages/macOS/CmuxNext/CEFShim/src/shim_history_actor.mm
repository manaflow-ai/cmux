// Agent visits per tab (RFD 0125 D5; the fork's cmux_tab_set_history_actor, API 37).

#include "shim_internal.h"

using namespace cmux_shim;

extern "C" {

int cmux_shim_tab_set_history_actor(int browser_id, int is_agent) {
  // cef_cmux.h API 37: 1 when the tab exists (UI thread), 0 otherwise or on an older fork.
  return cmux_shim::fork_api().tab_set_history_actor ? cmux_shim::fork_api().tab_set_history_actor(browser_id, is_agent ? 1 : 0) : 0;
}

}  // extern "C"
