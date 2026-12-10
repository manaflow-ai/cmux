# Any-content panes (a helper process's window shown in a pane, with all its input)

- Section: Panes
- Mac sends: control socket `remoteLayer.open {path | socket | sample | empty}`, `remoteLayer.state {tab}`
- Phone: none
- State: not from a phone
- Notes: the pane hosts the Core Animation context of a helper process running on the same Mac (`CALayerHost` by
  context id, Packages/Shared/CmuxRemoteLayerKit/PROTOCOL.md). A context id names a layer tree only inside one
  machine's window server, so a phone cannot show it, and iOS cannot run or host another app's process this way.
  The tab itself still appears in the phone's tab list with its title.
