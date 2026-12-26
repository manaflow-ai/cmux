public import CmuxNextCompat

/// The drain type lives in CmuxNextCompat; clients of `CmuxNextAgentActivity` keep naming it from here.
public typealias MainActorLineDrain<Value: Sendable> = CmuxNextCompat.MainActorLineDrain<Value>
