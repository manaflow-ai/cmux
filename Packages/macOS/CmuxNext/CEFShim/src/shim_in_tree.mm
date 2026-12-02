// Fork API 39 wrappers: in-tree pages (plans/cmux-next/in-tree-pages.md). Each returns NULL, 0 or -1 when the
// fork lacks the call. UI thread only.

#include "shim_internal.h"

using namespace cmux_shim;

extern "C" {

void* cmux_shim_browser_set_in_tree_hosting(int browser_id, void* container_view) {
  if (!fork_api().browser_set_in_tree_hosting) return nullptr;
  return fork_api().browser_set_in_tree_hosting(browser_id, container_view);
}

void* cmux_shim_browser_in_tree_content_view(int browser_id) {
  if (!fork_api().browser_in_tree_content_view) return nullptr;
  return fork_api().browser_in_tree_content_view(browser_id);
}

int cmux_shim_browser_in_tree_widget_drawing(int browser_id) {
  if (!fork_api().browser_in_tree_widget_drawing) return -1;
  return fork_api().browser_in_tree_widget_drawing(browser_id);
}

// BENCH lever 1, fork API 40: the page's frame at its new size starts now; it never waits (1 began, 0 declined, -1 none).
int cmux_shim_browser_in_tree_draw_now(int browser_id) {
  if (!fork_api().browser_in_tree_draw_now) return -1;
  return fork_api().browser_in_tree_draw_now(browser_id);
}

}  // extern "C"
