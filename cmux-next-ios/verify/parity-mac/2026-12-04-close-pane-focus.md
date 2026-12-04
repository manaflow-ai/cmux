# Focus after a pane closes (Cmd-W on a pane's last tab: the pane used last, else its split sibling; a held tab-switch key counts as a person's)

- Section: Panes
- Mac sends: `close-pane {pane}`; the focus after it is the Mac window's own view state (its focus history, then the closed pane's split sibling)
- Phone: the Panes page's Close Pane
- State: partial
- Notes: The phone has no Cmd-W and no focus history of its own: after Close Pane it shows the daemon's active pane, which follows the same rule (the pane used last, else the closed pane's sibling). Not verified on the simulator in this change.
