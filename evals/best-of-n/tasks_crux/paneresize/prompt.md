Fix `drag` and `fit` in `paneresize.py`, which size the panes of one row of a split (widths in cells).

Bug report: "Three panes 30/10/40 with minimum width 10. I dragged the first divider 25 cells right: the middle pane
went to -15 cells wide and the window got wider than the screen. Dragging it back left made the first pane 0 wide.
Locked panes and maximum widths are ignored too."

The module and function docstrings are the contract; keep the public API as it is.
