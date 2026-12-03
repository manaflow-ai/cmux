import CmuxDomain

// The new app's value types and the old data plane's share two names. Inside this target the
// plain name is always the new app's (CmuxDomain); the old values are reached through
// `TabContentAccess`, never by name.
typealias Workspace = CmuxDomain.Workspace
typealias WorkspaceTab = CmuxDomain.WorkspaceTab
