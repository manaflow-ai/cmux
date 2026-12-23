public import CmuxNextCompat
public import CmuxNextWakeups

/// Moved to CmuxNextWakeups so CmuxNextAgentList and other low-layer clients do not depend on
/// CmuxNextAgentActivity; importers of CmuxNextAgentActivity keep naming both types from here.
public typealias AgentActivityLineConnection = CmuxNextWakeups.AgentActivityLineConnection
public typealias MainActorLineDrain<Value: Sendable> = CmuxNextCompat.MainActorLineDrain<Value>
