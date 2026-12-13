- 2026-12-08 (perf-train/gate, logged for 9541662acb1, which reached the branch without its trailer; history
  is not rewritten): Sidebar-Look: no visual change. Three reason comments (`// wakeup-allow:`) stand above the
  three `while true` loops of `SidebarGroupDragSlots.swift` (`under`, `nearest`, `cover`) and say why each ends
  within the list. Comments only: the commit adds five `//` lines (three in that file, two in a test file) and
  removes or changes no line of code, so nothing the sidebar draws, lays out or does changes.
