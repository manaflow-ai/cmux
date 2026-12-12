// The list's before-commit reader (useListFolds.ts draws it beside the shell), in its own component file so the
// hook's module exports no component and this one only a component, which Fast Refresh keeps.
import { Component } from "react";

/// Reads the page before a commit changes it: `read` runs after the render and before any DOM write,
/// with the last commit's `view` and this one's. Draws nothing.
export class BeforeCommit<View> extends Component<{ view: View; read: (before: View, now: View) => void }> {
  override getSnapshotBeforeUpdate(previous: { view: View }) {
    this.props.read(previous.view, this.props.view);
    return null;
  }

  override componentDidUpdate() {}

  override render() {
    return null;
  }
}
