# A helper app as the left sidebar (`cmux helper sidebar set`, from the Chief entry down to the last workspace row)

- Section: Sidebar
- Mac sends: control socket `remoteLayer.sidebar.set {helper | sample}`, `remoteLayer.sidebar.clear`, `remoteLayer.sidebar.state`
- Phone: none
- State: not from a phone
- Notes: the sidebar region hosts the Core Animation context of a helper process running on the same Mac, as an
  any-content pane does (`2026-12-09-any-content-panes.md`). A context id names a layer tree only inside one
  machine's window server, and iOS cannot run or host another app's process this way. The phone's own workspace
  list is unchanged whichever sidebar the Mac shows.
