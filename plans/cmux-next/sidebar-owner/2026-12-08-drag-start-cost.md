- 2026-12-08 (sidebar-drag-perf/drag-start, logged for b3539335c3a, which reached the branch without its
  trailer): Sidebar-Look: no visual change. A group's lift in a long list costs the rows near the card, not the
  list or the group: the drop rules are asked about the window of slots a question reads, each slot's answer is
  kept, and a member row hidden under the card gets its view when the list's window can show it. The card (the
  same cut to the header and three rows), the slots, the spacing and the landing are what they were: said by
  reading the code; the suites that compare the windowed answers with the whole list's
  (`SidebarDocDragGeometryWindowTests`, `SidebarGroupDragSlotsTests`) had not run when this was logged. One
  narrow difference is known in b3539335c3a alone and is removed by the slug's next commit: a group grabbed by
  its stuck header while its top is scrolled more than 120 pt above the window, with a row of no height among
  its first four, shows one row fewer on the cut card. Regression: `SidebarGroupDragLiftCostTests`.
