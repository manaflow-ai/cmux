import CmuxDomain
import SwiftUI

/// Makes the screen of one workspace from its tabs.
///
/// The shell knows the tabs screen but not what a tab shows: the terminal renderer lives outside
/// this package. The app target, which sees both, hands the shell this closure, in which it builds
/// `WorkspaceScreen(workspace:tabs:content:)` with its tab content. Without one, the shell shows
/// the tabs screen whose tabs each say what they are (`PendingTabContent`).
///
/// A closure, not a type parameter: the shell's views stay plain types, and
/// `AppRoot(environment:)` reads the same with or without it.
public typealias WorkspaceScreenBuilder = @MainActor (Workspace, any WorkspaceTabs) -> AnyView
